import QtQuick
import qs.Commons as Commons

// AtlasTile — a single smoothly-animating squarified treemap block.
//
// Pooled and keyed by groupKey inside AtlasOverlay so switching metrics or
// freezing/killing a process glides every block smoothly across the canvas
// instead of recreating delegates.
Item {
  id: tile

  property string groupKey: ""
  property string appName: ""
  property string subtitle: ""
  property string wsLabel: ""
  property string primaryValue: ""
  property string secondaryValue: ""
  property real shareFraction: 0.0
  property int pidCount: 1
  property bool isProtected: false
  property bool frozen: false
  property bool selected: false
  property bool hasWindow: false
  property int paletteSlot: 0
  property bool isLightTheme: false

  property real targetX: 0
  property real targetY: 0
  property real targetW: 0
  property real targetH: 0

  signal clickedTile(string key)
  signal doubleClickedTile(string key)
  signal rightClickedTile(string key)

  readonly property color bgColor: Commons.Color.menu.background
  readonly property color fgColor: Commons.Color.menu.text
  readonly property color accentColor: Commons.Color.accent
  readonly property color frozenColor: isLightTheme ? "#0284c7" : "#7dcfff"
  readonly property string uiFont: Commons.Style.font.menuFamily

  // Harmonic palette blended gently against active Omarchy theme background
  readonly property var darkSwatches: ["#7aa2f7", "#bb9af7", "#7dcfff", "#9ece6a", "#e0af68", "#f7768e", "#2ac3de", "#ff9e64"]
  readonly property var lightSwatches: ["#2563eb", "#7c3aed", "#0284c7", "#16a34a", "#d97706", "#e11d48", "#0d9488", "#ea580c"]
  readonly property color swatchColor: {
    var arr = tile.isLightTheme ? lightSwatches : darkSwatches
    var idx = Math.abs(tile.paletteSlot) % arr.length
    return arr[idx]
  }

  readonly property real inset: 3
  x: targetX + inset
  y: targetY + inset
  width: Math.max(0, targetW - inset * 2)
  height: Math.max(0, targetH - inset * 2)

  property real appearOpacity: 0.0
  opacity: appearOpacity

  Behavior on x { NumberAnimation { duration: 360; easing.type: Easing.OutCubic } }
  Behavior on y { NumberAnimation { duration: 360; easing.type: Easing.OutCubic } }
  Behavior on width { NumberAnimation { duration: 360; easing.type: Easing.OutCubic } }
  Behavior on height { NumberAnimation { duration: 360; easing.type: Easing.OutCubic } }
  Behavior on appearOpacity { NumberAnimation { duration: 220; easing.type: Easing.OutCubic } }

  Component.onCompleted: {
    Qt.callLater(function () { tile.appearOpacity = 1.0 })
  }

  readonly property bool showHeader: width >= 54 && height >= 32
  readonly property bool showWsBadge: width >= 118 && height >= 56 && tile.wsLabel !== ""
  readonly property bool showBigMetric: width >= 148 && height >= 94
  readonly property bool showMetric: width >= 66 && height >= 48
  readonly property bool showSubtitle: width >= 158 && height >= 112 && tile.subtitle !== ""

  Rectangle {
    id: surface
    anchors.fill: parent
    radius: Math.min(10, Math.max(4, Math.min(width, height) * 0.14))
    clip: true

    color: {
      if (tile.frozen) {
        return Qt.tint(tile.bgColor, Qt.rgba(tile.frozenColor.r, tile.frozenColor.g, tile.frozenColor.b, tile.isLightTheme ? 0.16 : 0.14))
      }
      var alpha = tile.selected
        ? (tile.isLightTheme ? 0.24 : 0.28)
        : (tileMouse.containsMouse ? (tile.isLightTheme ? 0.18 : 0.21) : (tile.isLightTheme ? 0.12 : 0.14))
      return Qt.tint(tile.bgColor, Qt.rgba(tile.swatchColor.r, tile.swatchColor.g, tile.swatchColor.b, alpha))
    }

    border.width: tile.selected ? 2.0 : (tileMouse.containsMouse || tile.frozen ? 1.5 : 1.0)
    border.color: {
      if (tile.frozen) return Qt.rgba(tile.frozenColor.r, tile.frozenColor.g, tile.frozenColor.b, tile.selected ? 1.0 : 0.78)
      if (tile.selected) return tile.accentColor
      if (tileMouse.containsMouse) return Qt.rgba(tile.swatchColor.r, tile.swatchColor.g, tile.swatchColor.b, 0.85)
      return Qt.rgba(tile.swatchColor.r, tile.swatchColor.g, tile.swatchColor.b, tile.isLightTheme ? 0.42 : 0.34)
    }

    Behavior on color { ColorAnimation { duration: 160 } }
    Behavior on border.color { ColorAnimation { duration: 140 } }

    // Left accent edge bar for quick visual separation
    Rectangle {
      visible: surface.width >= 36
      anchors.left: parent.left
      anchors.top: parent.top
      anchors.bottom: parent.bottom
      width: 3
      color: tile.frozen ? tile.frozenColor : tile.swatchColor
      opacity: tile.selected ? 1.0 : 0.75
    }

    // Diagonal frost stripes when frozen (SIGSTOP)
    Canvas {
      id: frostCanvas
      anchors.fill: parent
      visible: tile.frozen && width > 12 && height > 12
      onVisibleChanged: if (visible) requestPaint()
      onWidthChanged: if (visible) requestPaint()
      onHeightChanged: if (visible) requestPaint()
      onPaint: {
        var ctx = getContext("2d")
        ctx.reset()
        ctx.strokeStyle = tile.isLightTheme ? "rgba(2, 132, 199, 0.16)" : "rgba(125, 207, 255, 0.13)"
        ctx.lineWidth = 4
        var step = 16
        for (var x = -height; x < width + height; x += step) {
          ctx.beginPath()
          ctx.moveTo(x, 0)
          ctx.lineTo(x + height, height)
          ctx.stroke()
        }
      }
    }

    // Tile content
    Item {
      anchors.fill: parent
      anchors.leftMargin: 10
      anchors.rightMargin: 8
      anchors.topMargin: 7
      anchors.bottomMargin: 7

      // Top row: app name + workspace badge
      Row {
        id: topRow
        visible: tile.showHeader
        anchors.top: parent.top
        anchors.left: parent.left
        anchors.right: parent.right
        spacing: 6

        Text {
          width: Math.max(12, parent.width - (wsPill.visible ? wsPill.width + 6 : 0))
          anchors.verticalCenter: parent.verticalCenter
          text: (tile.frozen ? "❄ " : "") + tile.appName
          textFormat: Text.PlainText
          color: tile.frozen ? tile.frozenColor : tile.fgColor
          font.family: tile.uiFont
          font.pixelSize: tile.showBigMetric ? 13 : 11
          font.weight: Font.DemiBold
          elide: Text.ElideRight
        }

        Rectangle {
          id: wsPill
          visible: tile.showWsBadge
          anchors.verticalCenter: parent.verticalCenter
          width: wsTxt.implicitWidth + 10
          height: 18
          radius: 5
          color: Qt.rgba(tile.bgColor.r, tile.bgColor.g, tile.bgColor.b, 0.72)
          border.width: 1
          border.color: Qt.rgba(tile.fgColor.r, tile.fgColor.g, tile.fgColor.b, 0.16)

          Text {
            id: wsTxt
            anchors.centerIn: parent
            text: tile.wsLabel
            textFormat: Text.PlainText
            color: Qt.rgba(tile.fgColor.r, tile.fgColor.g, tile.fgColor.b, 0.78)
            font.family: tile.uiFont
            font.pixelSize: 10
            font.weight: Font.Medium
          }
        }
      }

      // Bottom stack: big primary metric + optional subtitle
      Column {
        visible: tile.showMetric
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.bottom: parent.bottom
        spacing: 2

        Text {
          width: parent.width
          text: tile.primaryValue
          textFormat: Text.PlainText
          color: tile.frozen ? tile.frozenColor : tile.fgColor
          font.family: tile.uiFont
          font.pixelSize: tile.showBigMetric ? 20 : 12
          font.weight: Font.Bold
          elide: Text.ElideRight
        }

        Text {
          visible: tile.showSubtitle
          width: parent.width
          text: tile.frozen
            ? ("FROZEN · " + tile.pidCount + (tile.pidCount === 1 ? " PID" : " PIDs"))
            : (tile.subtitle + (tile.secondaryValue !== "" ? ("  ·  " + tile.secondaryValue) : ""))
          textFormat: Text.PlainText
          color: Qt.rgba(tile.fgColor.r, tile.fgColor.g, tile.fgColor.b, 0.64)
          font.family: tile.uiFont
          font.pixelSize: 11
          elide: Text.ElideRight
        }

        // Subtle proportional share meter on large tiles
        Rectangle {
          visible: tile.showBigMetric
          width: parent.width
          height: 3
          radius: 1.5
          color: Qt.rgba(tile.fgColor.r, tile.fgColor.g, tile.fgColor.b, 0.12)

          Rectangle {
            height: parent.height
            width: Math.max(6, parent.width * Math.min(1.0, tile.shareFraction))
            radius: 1.5
            color: tile.frozen ? tile.frozenColor : tile.swatchColor
            opacity: 0.85
            Behavior on width { NumberAnimation { duration: 360; easing.type: Easing.OutCubic } }
          }
        }
      }
    }

    MouseArea {
      id: tileMouse
      anchors.fill: parent
      hoverEnabled: true
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      cursorShape: Qt.PointingHandCursor

      onClicked: function (mouse) {
        if (mouse.button === Qt.RightButton) {
          tile.rightClickedTile(tile.groupKey)
        } else {
          tile.clickedTile(tile.groupKey)
        }
      }
      onDoubleClicked: function (mouse) {
        if (mouse.button === Qt.LeftButton) {
          tile.doubleClickedTile(tile.groupKey)
        }
      }
    }
  }
}
