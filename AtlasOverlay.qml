import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import Quickshell.Hyprland
import Quickshell.Widgets
import QtQuick
import QtQuick.Effects
import qs.Commons as Commons
import "TreemapLayout.js" as Treemap

// AtlasOverlay — live animated RAM / CPU / GPU / Disk I/O squarified treemap
// with ScreencopyView live window previews and verified SIGSTOP freeze/thaw.
//
// Declares keepLoaded: true in manifest.json so frozen PIDs tracked by Atlas
// remain tracked across overlay opens/closes and can be thawed cleanly from
// the bar or on shell unload.
//
// Summon payloads (JSON):
//   {} or {"action":"open","metric":"ram|cpu|gpu|io"}
//   {"action":"thawAll"}
Item {
  id: root

  property var shell: null
  property var manifest: null

  property bool opened: false
  property string metric: "ram"          // "ram" | "cpu" | "gpu" | "io"
  property bool paused: false

  // Live telemetry state
  property var groups: []
  property string selectedKey: ""
  property string confirmKillKey: ""
  property string statusToast: ""
  property bool toastVisible: false

  property real memUsedMb: 0
  property real memTotalMb: 0
  property int sysCpuPct: 0
  property real totalGpuMb: 0
  property real totalIoMbs: 0
  property var cpuTempC: null
  property var batteryWatts: null
  property int batteryCap: -1
  property string batteryStatus: ""
  property int frozenGroupCount: 0

  // Previous tick snapshot for in-memory delta calculation
  property double _prevTsMs: 0
  property double _prevCpuTotal: 0
  property double _prevCpuIdle: 0
  property var _prevGroupMap: ({})

  // Pooled AtlasTile instances keyed by groupKey for butter-smooth reflow
  property var _tilePool: ({})
  // Tracked "pid:starttime" specs frozen by Atlas (synced with ~/.local/state/omarchy-atlas/owned-frozen.json)
  property var _atlasFrozenSpecs: ({})
  property var _signalQueue: []
  property bool _destroying: false
  property bool _hasPersistedFreezeActivity: false
  property int _signalEpoch: 0
  readonly property string sessionId: String(Date.now()) + "-" + Math.floor(Math.random() * 1000000000)

  property var _activeScreen: Quickshell.screens.length > 0 ? Quickshell.screens[0] : null
  readonly property string stateDir: Quickshell.env("HOME") + "/.local/state/omarchy-atlas"
  readonly property string statePath: stateDir + "/state.json"
  readonly property string probeScriptPath: {
    var u = String(Qt.resolvedUrl("probe.py"))
    return u.indexOf("file://") === 0 ? u.substring(7) : u
  }
  readonly property int maxProbeBytes: 1048576

  // ---- Reactive user settings from shell.barConfig ----
  readonly property var widgetSettings: {
    var cfg = root.shell && root.shell.barConfig ? root.shell.barConfig : null
    var layout = cfg && cfg.layout ? cfg.layout : null
    var sections = ["left", "center", "right"]
    var targetId = root.manifest && root.manifest.id ? String(root.manifest.id) : "newtorob.atlas"
    if (layout) {
      for (var s = 0; s < sections.length; s++) {
        var arr = layout[sections[s]]
        if (!Array.isArray(arr)) continue
        for (var i = 0; i < arr.length; i++) {
          if (arr[i] && String(arr[i].id || "") === targetId) return arr[i]
        }
      }
    }
    return ({})
  }

  readonly property string defaultMetric: {
    var m = String(widgetSettings.defaultMetric || "ram")
    return (m === "cpu" || m === "gpu" || m === "io") ? m : "ram"
  }
  readonly property int refreshIntervalMs: {
    var n = Math.floor(Number(widgetSettings.refreshIntervalMs))
    return (isFinite(n) && n >= 750) ? Math.min(5000, n) : 1500
  }
  readonly property bool showSystemProcs: widgetSettings.showSystemProcs !== undefined
    ? widgetSettings.showSystemProcs === true : true

  onShowSystemProcsChanged: if (root.opened) root.relayoutTiles()

  // ---- All-4-edge bar clearance ----
  readonly property string barPosition: (root.shell && root.shell.bar && root.shell.bar.position)
    ? String(root.shell.bar.position) : "top"
  readonly property real barSize: (root.shell && root.shell.bar && !root.shell.bar.barHidden && root.shell.bar.barSize > 0)
    ? Number(root.shell.bar.barSize) : 0
  readonly property real barTop: barPosition === "top" ? barSize : 0
  readonly property real barBottom: barPosition === "bottom" ? barSize : 0
  readonly property real barLeft: barPosition === "left" ? barSize : 0
  readonly property real barRight: barPosition === "right" ? barSize : 0

  // ---- Theme tokens (dark & light adaptive) ----
  readonly property color bgColor: Commons.Color.menu.background
  readonly property color fgColor: Commons.Color.menu.text
  readonly property color borderColor: Commons.Color.menu.border
  readonly property color scrimColor: Commons.Color.menu.scrim
  readonly property color accentColor: Commons.Color.accent
  readonly property color urgentColor: Commons.Color.urgent
  readonly property bool isLightTheme: (bgColor.r * 0.299 + bgColor.g * 0.587 + bgColor.b * 0.114) > 0.5
  readonly property color frozenColor: isLightTheme ? "#0284c7" : "#7dcfff"
  readonly property string uiFont: Commons.Style.font.menuFamily

  readonly property var selectedGroup: {
    for (var i = 0; i < root.groups.length; i++) {
      if (root.groups[i].key === root.selectedKey) return root.groups[i]
    }
    return root.groups.length > 0 ? root.groups[0] : null
  }

  readonly property var selectedToplevel: root.findWaylandToplevel(root.selectedGroup)

  FileView {
    id: stateWriter
    path: root.statePath
    atomicWrites: true
    printErrors: false
  }

  // -------------------------------------------------------------------------
  // Lifecycle — Omarchy shell overlay contract
  // -------------------------------------------------------------------------

  function open(payloadJson) {
    var action = "open"
    var requestedMetric = ""
    if (payloadJson && String(payloadJson).trim() !== "") {
      try {
        var obj = JSON.parse(String(payloadJson))
        if (obj && typeof obj === "object") {
          if (obj.action) action = String(obj.action)
          if (obj.metric) requestedMetric = String(obj.metric)
        }
      } catch (e) {}
    }

    if (action === "thawAll") {
      root.thawAllFrozen()
      return
    }

    if (requestedMetric === "ram" || requestedMetric === "cpu" || requestedMetric === "gpu" || requestedMetric === "io") {
      root.metric = requestedMetric
    } else if (!root.opened) {
      root.metric = root.defaultMetric
    }

    root.resolveFocusedScreen()
    Hyprland.refreshToplevels()
    root.paused = false
    root.confirmKillKey = ""
    root.opened = true
    root.triggerSample()
    warmupTimer.restart()
    sampleTimer.restart()
  }

  function close() {
    root.opened = false
    root.confirmKillKey = ""
    warmupTimer.stop()
    sampleTimer.stop()
    killConfirmTimer.stop()
  }

  // Grab a quick second tick ~350ms after open so CPU % and Disk I/O rates
  // populate almost instantly instead of waiting a full refresh interval.
  Timer {
    id: warmupTimer
    interval: 380
    repeat: false
    onTriggered: if (root.opened && !root.paused) root.triggerSample()
  }

  Component.onCompleted: {
    // Hydrate any persisted Atlas-owned freezes (e.g. after an incomplete thaw
    // or shell crash) and initialize the owner-only 0700 state directory.
    root.syncOwnedFromHelper()
  }

  function syncOwnedFromHelper() {
    if (root._destroying || ownedSyncProc.running) return
    ownedSyncProc.startedEpoch = root._signalEpoch
    ownedSyncProc.command = ["python3", root.probeScriptPath, "owned"]
    ownedSyncProc.running = true
  }

  Process {
    id: ownedSyncProc
    property int startedEpoch: 0
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root._destroying) return
        var raw = String(text || "").trim()
        if (raw.length > 0 && raw.length < root.maxProbeBytes) {
          try {
            var res = JSON.parse(raw)
            if (res && res.ok === true && Array.isArray(res.owned)) {
              if (!signalProc.running && signalProc.activeJob === null && root._signalQueue.length === 0 && ownedSyncProc.startedEpoch === root._signalEpoch) {
                var synced = ({})
                for (var i = 0; i < res.owned.length; i++) {
                  synced[String(res.owned[i])] = true
                }
                root._atlasFrozenSpecs = synced
                root._hasPersistedFreezeActivity = (res.owned.length > 0)
              }
            }
          } catch (e) {}
        }
        root.recomputeFrozenBadge()
      }
    }
    onExited: function (code) {
      if (!root._destroying && code !== 0) root.recomputeFrozenBadge()
    }
  }

  Component.onDestruction: {
    root._destroying = true
    root._signalQueue = []

    // Coordinate shutdown with any active stop job and resume ONLY freezes
    // Atlas owns (never third-party stopped processes). Passing --session
    // fences off late-starting stop jobs from this instance, and --wait-pid
    // lets the detached helper abort and await an in-flight stop via pidfd.
    var activeStopPid = 0
    var hasInFlightStop = false
    if (signalProc.activeJob !== null && signalProc.activeJob.action === "stop") {
      hasInFlightStop = true
      var pid = Number(signalProc.processId)
      if (isFinite(pid) && pid > 1) activeStopPid = Math.floor(pid)
    }

    var ownedCount = Object.keys(root._atlasFrozenSpecs).length
    if (ownedCount > 0 || hasInFlightStop || root._hasPersistedFreezeActivity) {
      var cmd = ["python3", root.probeScriptPath, "thaw-owned", "--session", root.sessionId]
      if (activeStopPid > 0) {
        cmd.push("--wait-pid")
        cmd.push(String(activeStopPid))
      }
      Quickshell.execDetached(cmd)
    }
    root.destroyAllTiles()
  }

  function resolveFocusedScreen() {
    var mon = Hyprland.focusedMonitor
    var screens = Quickshell.screens
    if (mon) {
      for (var i = 0; i < screens.length; i++) {
        if (screens[i] && screens[i].name === mon.name) {
          root._activeScreen = screens[i]
          return
        }
      }
    }
    if (screens.length > 0) root._activeScreen = screens[0]
  }

  // -------------------------------------------------------------------------
  // Telemetry Sampling (read-only probe.py sample + JS tick deltas)
  // -------------------------------------------------------------------------

  Timer {
    id: sampleTimer
    interval: root.refreshIntervalMs
    running: root.opened && !root.paused
    repeat: true
    onTriggered: root.triggerSample()
  }

  function triggerSample() {
    if (root._destroying || sampleProc.running) return
    sampleProc.startedEpoch = root._signalEpoch
    sampleProc.command = ["python3", root.probeScriptPath, "sample"]
    sampleProc.running = true
  }

  Process {
    id: sampleProc
    property int startedEpoch: 0
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        if (root._destroying) return
        var raw = String(text || "")
        if (raw.length === 0 || raw.length >= root.maxProbeBytes) return
        try {
          var snap = JSON.parse(raw)
          if (snap && typeof snap === "object") root.applySnapshot(snap, sampleProc.startedEpoch)
        } catch (e) {}
      }
    }
  }

  function hashKey(str) {
    var h = 2166136261
    var s = String(str || "")
    for (var i = 0; i < s.length; i++) {
      h ^= s.charCodeAt(i)
      h = (h * 16777619) >>> 0
    }
    return h
  }

  function applySnapshot(snap, snapEpoch) {
    var tsMs = Number(snap.tsMs || Date.now())
    var dtSec = (root._prevTsMs > 0 && tsMs > root._prevTsMs) ? ((tsMs - root._prevTsMs) / 1000.0) : 0
    var cpuCount = Math.max(1, Number(snap.cpuCount || 1))
    var clkTck = Math.max(1, Number(snap.clkTck || 100))

    var curCpuTotal = Number(snap.cpuTotalTicks || 0)
    var curCpuIdle = Number(snap.cpuIdleTicks || 0)
    if (root._prevCpuTotal > 0 && curCpuTotal > root._prevCpuTotal) {
      var dTot = curCpuTotal - root._prevCpuTotal
      var dIdle = Math.max(0, curCpuIdle - root._prevCpuIdle)
      root.sysCpuPct = Math.max(0, Math.min(100, Math.round(((dTot - dIdle) / dTot) * 100)))
    }
    root._prevCpuTotal = curCpuTotal
    root._prevCpuIdle = curCpuIdle

    if (snap.mem) {
      root.memUsedMb = Number(snap.mem.usedMb || 0)
      root.memTotalMb = Number(snap.mem.totalMb || 0)
    }
    root.cpuTempC = (snap.cpuTempC !== undefined && snap.cpuTempC !== null) ? Number(snap.cpuTempC) : null
    if (snap.battery) {
      root.batteryWatts = (snap.battery.watts !== undefined && snap.battery.watts !== null) ? Number(snap.battery.watts) : null
      root.batteryCap = Number(snap.battery.capacity !== undefined ? snap.battery.capacity : -1)
      root.batteryStatus = String(snap.battery.status || "")
    }

    var rawGroups = Array.isArray(snap.groups) ? snap.groups : []
    var nextPrevMap = ({})
    var enriched = []
    var sumGpuMb = 0
    var sumIoMbs = 0
    var ownedFrozenCnt = 0

    for (var i = 0; i < rawGroups.length; i++) {
      var g = rawGroups[i]
      if (!g || !g.key) continue
      var prev = root._prevGroupMap[g.key]

      var cpuPct = 0.0
      var gpuPct = 0.0
      var ioMbs = 0.0

      if (prev && dtSec > 0.1) {
        var dTicks = Math.max(0, Number(g.ticks || 0) - prev.ticks)
        // Normalized 0..100% of total machine capacity
        cpuPct = Math.min(100.0, (dTicks / (clkTck * dtSec * cpuCount)) * 100.0)

        var dGpuNs = Math.max(0, Number(g.gpuNs || 0) - prev.gpuNs)
        gpuPct = Math.min(100.0, (dGpuNs / (dtSec * 1e9)) * 100.0)

        var dIo = Math.max(0, Number(g.ioBytes || 0) - prev.ioBytes)
        ioMbs = dIo / (1024.0 * 1024.0 * dtSec)
      }

      if (g.frozen) {
        cpuPct = 0.0
      }
      if (g.ownedFrozen === true) {
        ownedFrozenCnt++
      }

      var ramMb = Math.max(0, Number(g.ramMb || 0))
      var gpuMb = Math.max(0, Number(g.gpuMb || 0))
      sumGpuMb += gpuMb
      sumIoMbs += ioMbs

      nextPrevMap[g.key] = {
        ticks: Number(g.ticks || 0),
        gpuNs: Number(g.gpuNs || 0),
        ioBytes: Number(g.ioBytes || 0)
      }

      enriched.push({
        key: String(g.key),
        name: String(g.name || "process"),
        title: String(g.title || ""),
        wsLabel: String(g.wsLabel || ""),
        wsId: Number(g.wsId || 0),
        windowAddress: String(g.windowAddress || ""),
        protectedFlag: g.protected === true,
        frozen: g.frozen === true,
        ownedFrozen: g.ownedFrozen === true,
        stoppedCount: Number(g.stoppedCount || 0),
        ramMb: ramMb,
        cpuPct: cpuPct,
        gpuMb: gpuMb,
        gpuPct: gpuPct,
        ioMbs: ioMbs,
        ioTotalMb: Number(g.ioBytes || 0) / (1024.0 * 1024.0),
        pidCount: Number(g.pidCount || 1),
        ports: Array.isArray(g.ports) ? g.ports : [],
        targets: Array.isArray(g.targets) ? g.targets : [],
        frozenTargets: Array.isArray(g.frozenTargets) ? g.frozenTargets : [],
        ownedFrozenTargets: Array.isArray(g.ownedFrozenTargets) ? g.ownedFrozenTargets : [],
        topProcs: Array.isArray(g.topProcs) ? g.topProcs : [],
        paletteSlot: root.hashKey(g.key) % 8
      })
    }

    if (!signalProc.running && signalProc.activeJob === null && root._signalQueue.length === 0 && snapEpoch === root._signalEpoch && Array.isArray(snap.ownedFrozen)) {
      var syncedOwned = ({})
      for (var oi = 0; oi < snap.ownedFrozen.length; oi++) {
        syncedOwned[String(snap.ownedFrozen[oi])] = true
      }
      root._atlasFrozenSpecs = syncedOwned
      root._hasPersistedFreezeActivity = (snap.ownedFrozen.length > 0)
    }

    root._prevTsMs = tsMs
    root._prevGroupMap = nextPrevMap
    root.totalGpuMb = sumGpuMb
    root.totalIoMbs = sumIoMbs
    var trackedPending = Object.keys(root._atlasFrozenSpecs).length
    root.frozenGroupCount = Math.max(ownedFrozenCnt, trackedPending > 0 ? 1 : 0)
    root.groups = enriched

    // Keep selection stable if still present; otherwise pick largest in active metric
    var hasSel = false
    for (var s = 0; s < enriched.length; s++) {
      if (enriched[s].key === root.selectedKey) { hasSel = true; break }
    }
    if (!hasSel && enriched.length > 0) {
      root.selectedKey = enriched[0].key
    }

    root.relayoutTiles()
    root.syncStateFile()
  }

  // -------------------------------------------------------------------------
  // Formatting & Treemap Pool Layout
  // -------------------------------------------------------------------------

  function formatMb(mb) {
    if (mb >= 1024) return (mb / 1024.0).toFixed(2) + " GB"
    if (mb >= 100) return Math.round(mb) + " MB"
    if (mb >= 1) return mb.toFixed(1) + " MB"
    return "0 MB"
  }

  function formatIo(mbs, totalMb) {
    if (mbs >= 0.1) return mbs.toFixed(1) + " MB/s"
    if (totalMb >= 1024) return (totalMb / 1024.0).toFixed(1) + " GB tot"
    if (totalMb >= 1) return Math.round(totalMb) + " MB tot"
    return "0 B/s"
  }

  function metricWeight(g, m) {
    if (m === "ram") return Math.max(8, g.ramMb)
    if (m === "cpu") {
      // Keep frozen tiles visible as crisp icy blocks so you can click to Thaw
      if (g.frozen) return 1.8
      return Math.max(0.35, g.cpuPct)
    }
    if (m === "gpu") {
      if (g.gpuMb > 0.5 || g.gpuPct > 0.1) return g.gpuMb + g.gpuPct * 16.0
      return 0
    }
    // Disk I/O: prioritize active live MB/s, fall back softly to cumulative I/O
    if (g.ioMbs >= 0.05) return g.ioMbs * 25.0 + Math.min(20, g.ioTotalMb * 0.02)
    return g.ioTotalMb > 0.5 ? Math.max(0.4, Math.sqrt(g.ioTotalMb)) : 0
  }

  function primaryLabel(g, m) {
    if (m === "ram") return root.formatMb(g.ramMb)
    if (m === "cpu") return g.frozen ? "0.0%" : (g.cpuPct >= 10 ? g.cpuPct.toFixed(0) + "%" : g.cpuPct.toFixed(1) + "%")
    if (m === "gpu") return root.formatMb(g.gpuMb) + (g.gpuPct >= 1 ? (" · " + Math.round(g.gpuPct) + "%") : "")
    return root.formatIo(g.ioMbs, g.ioTotalMb)
  }

  function secondaryLabel(g, m) {
    if (m === "ram") return g.cpuPct >= 0.5 ? (g.cpuPct.toFixed(1) + "% CPU") : (g.pidCount + (g.pidCount === 1 ? " PID" : " PIDs"))
    if (m === "cpu") return root.formatMb(g.ramMb)
    if (m === "gpu") return root.formatMb(g.ramMb) + " RAM"
    return root.formatMb(g.ramMb) + " RAM"
  }

  function visibleGroupsForMetric() {
    var out = []
    for (var i = 0; i < root.groups.length; i++) {
      var g = root.groups[i]
      if (!root.showSystemProcs && g.protectedFlag) continue
      var w = root.metricWeight(g, root.metric)
      if (w <= 0 && !g.frozen) continue
      out.push({
        key: g.key,
        weight: Math.max(0.25, w),
        group: g
      })
    }
    // If GPU or Disk I/O has no active items yet, show top RAM groups lightly so canvas stays informative
    if (out.length === 0 && root.groups.length > 0) {
      for (var j = 0; j < Math.min(8, root.groups.length); j++) {
        var fb = root.groups[j]
        if (!root.showSystemProcs && fb.protectedFlag) continue
        out.push({ key: fb.key, weight: Math.max(10, fb.ramMb), group: fb })
      }
    }
    return out
  }

  function relayoutTiles() {
    if (!treemapCanvas || treemapCanvas.width <= 10 || treemapCanvas.height <= 10) return

    var items = root.visibleGroupsForMetric()
    var totalW = 0
    for (var t = 0; t < items.length; t++) totalW += items[t].weight
    var pad = 4
    var rects = Treemap.compute(items, pad, pad, treemapCanvas.width - pad * 2, treemapCanvas.height - pad * 2)

    var alive = ({})
    for (var i = 0; i < rects.length; i++) {
      var r = rects[i]
      var g = r.item.data.group
      var share = totalW > 0 ? (r.item.data.weight / totalW) : 0
      alive[g.key] = true

      var tile = root._tilePool[g.key]
      if (!tile) {
        tile = tileComponent.createObject(treemapCanvas, {
          groupKey: g.key,
          targetX: r.x,
          targetY: r.y,
          targetW: r.w,
          targetH: r.h
        })
        if (!tile) continue
        root._tilePool[g.key] = tile
      }

      tile.appName = g.name
      tile.subtitle = g.title
      tile.wsLabel = g.wsLabel
      tile.primaryValue = root.primaryLabel(g, root.metric)
      tile.secondaryValue = root.secondaryLabel(g, root.metric)
      tile.shareFraction = share
      tile.pidCount = g.pidCount
      tile.isProtected = g.protectedFlag
      tile.frozen = g.frozen
      tile.selected = (g.key === root.selectedKey)
      tile.hasWindow = (g.windowAddress !== "")
      tile.paletteSlot = g.paletteSlot
      tile.isLightTheme = root.isLightTheme
      tile.targetX = r.x
      tile.targetY = r.y
      tile.targetW = r.w
      tile.targetH = r.h
    }

    // Prune tiles that exited the current view
    var nextPool = ({})
    for (var k in root._tilePool) {
      if (alive[k]) {
        nextPool[k] = root._tilePool[k]
      } else {
        if (root._tilePool[k]) root._tilePool[k].destroy()
      }
    }
    root._tilePool = nextPool
  }

  function destroyAllTiles() {
    for (var k in root._tilePool) {
      if (root._tilePool[k]) root._tilePool[k].destroy()
    }
    root._tilePool = ({})
  }

  Component {
    id: tileComponent

    AtlasTile {
      onClickedTile: function (key) {
        root.selectedKey = key
        root.confirmKillKey = ""
        root.relayoutTiles()
      }
      onDoubleClickedTile: function (key) {
        root.selectedKey = key
        root.focusSelected()
      }
      onRightClickedTile: function (key) {
        root.selectedKey = key
        root.toggleFreezeSelected()
      }
    }
  }

  // -------------------------------------------------------------------------
  // Actions: Focus, Verified Freeze/Thaw, Two-Step Kill
  // -------------------------------------------------------------------------

  function normAddr(a) {
    return String(a || "").toLowerCase().replace(/^0x/, "").replace(/[^0-9a-f]/g, "")
  }

  function findWaylandToplevel(grp) {
    if (!grp || !grp.windowAddress) return null
    var targetNorm = root.normAddr(grp.windowAddress)
    var vals = Hyprland.toplevels.values
    for (var i = 0; i < vals.length; i++) {
      var ht = vals[i]
      if (ht && root.normAddr(ht.address) === targetNorm && ht.wayland)
        return ht.wayland
    }
    return null
  }

  function focusSelected() {
    var g = root.selectedGroup
    if (!g || !g.windowAddress) {
      root.showToast("Background process has no window to focus")
      return
    }
    var wl = root.findWaylandToplevel(g)
    if (wl) {
      wl.activate()
    } else {
      Hyprland.dispatch('hl.dsp.focus({ window = "address:0x' + root.normAddr(g.windowAddress) + '" })')
    }
    root.close()
  }

  function _hasQueuedStop() {
    for (var i = 0; i < root._signalQueue.length; i++) {
      if (root._signalQueue[i] && root._signalQueue[i].action === "stop") return true
    }
    return false
  }

  function sendVerifiedSignal(action, targets, label) {
    if (root._destroying) return
    if (!Array.isArray(targets) || targets.length === 0) return
    var dedup = []
    var seen = ({})
    for (var i = 0; i < targets.length; i++) {
      var s = String(targets[i] || "").trim()
      if (s !== "" && !seen[s]) {
        seen[s] = true
        dedup.push(s)
      }
    }
    if (dedup.length === 0) return

    root._signalEpoch++
    if (action === "stop") root._hasPersistedFreezeActivity = true

    var nextQ = root._signalQueue.slice()
    nextQ.push({ action: action, targets: dedup, label: String(label || "") })
    root._signalQueue = nextQ
    root._drainSignalQueue()
  }

  function _drainSignalQueue() {
    if (root._destroying) return
    if (signalProc.running || signalProc.activeJob !== null) return
    if (root._signalQueue.length === 0) return
    var job = root._signalQueue[0]
    root._signalQueue = root._signalQueue.slice(1)

    signalProc.activeJob = job
    signalProc.procExited = false
    signalProc.stdoutDone = false
    signalProc.exitCodeVal = -1
    signalProc.collectedText = ""
    if (job.action === "thaw-owned") {
      signalProc.pendingStdin = ""
      signalProc.command = ["python3", root.probeScriptPath, "thaw-owned"]
      signalProc.stdinEnabled = false
    } else if (job.action === "stop") {
      root._hasPersistedFreezeActivity = true
      signalProc.pendingStdin = job.targets.join("\n") + "\n"
      signalProc.command = ["python3", root.probeScriptPath, "signal", "stop", "--session", root.sessionId, "-"]
      signalProc.stdinEnabled = true
    } else {
      signalProc.pendingStdin = job.targets.join("\n") + "\n"
      signalProc.command = ["python3", root.probeScriptPath, "signal", job.action, "-"]
      signalProc.stdinEnabled = true
    }
    signalProc.running = true
  }

  function _reconcileSignalOutcome(job, res) {
    if (root._destroying) return
    var action = job ? job.action : ""
    var label = job ? job.label : ""
    var sent = job ? job.targets : []

    if (!res || res.ok !== true) {
      // Never drop recovery records when helper fails or returns invalid output;
      // re-sync from owned-frozen.json so any partial stop stays tracked.
      if (action === "cont" || action === "thaw-owned") {
        root.showToast("Thaw failed — Atlas-frozen targets kept for retry")
      } else if (action === "stop") {
        root.showToast("Freeze failed for " + label)
      } else {
        root.showToast("Signal failed for " + label)
      }
      root.syncOwnedFromHelper()
      root.recomputeFrozenBadge()
      quickRefreshTimer.restart()
      return
    }

    var confirmed = Array.isArray(res.confirmed) ? res.confirmed : []
    var gone = Array.isArray(res.gone) ? res.gone : []
    var failed = Array.isArray(res.failed) ? res.failed : []
    var skipped = Array.isArray(res.skipped) ? res.skipped : []

    var resolvedMap = ({})
    for (var i = 0; i < confirmed.length; i++) resolvedMap[confirmed[i]] = true
    for (var g = 0; g < gone.length; g++) resolvedMap[gone[g]] = true

    var nextFrozen = ({})
    if (Array.isArray(res.owned)) {
      for (var oi = 0; oi < res.owned.length; oi++) {
        nextFrozen[String(res.owned[oi])] = true
      }
    } else {
      for (var existing in root._atlasFrozenSpecs) {
        nextFrozen[existing] = true
      }
      if (action === "stop") {
        for (var c = 0; c < confirmed.length; c++) nextFrozen[confirmed[c]] = true
      } else if (action === "cont" || action === "term" || action === "thaw-owned") {
        for (var r in resolvedMap) delete nextFrozen[r]
      }
    }

    if (action === "stop") {
      if (res.limitReached === true) {
        if (confirmed.length > 0) {
          root.showToast("❄ Froze " + confirmed.length + " PIDs (recovery state limit reached)")
        } else {
          root.showToast("Freeze skipped — recovery state limit reached")
        }
      } else if (confirmed.length > 0 && failed.length === 0) {
        root.showToast("❄ Froze " + label + " (" + confirmed.length + (confirmed.length === 1 ? " PID" : " PIDs") + " · 0% CPU)")
      } else if (confirmed.length > 0) {
        root.showToast("❄ Froze " + confirmed.length + " PIDs (" + failed.length + " skipped)")
      } else if (skipped.length > 0) {
        root.showToast(label + " is already stopped externally")
      } else {
        root.showToast("Could not freeze " + label)
      }
    } else if (action === "thaw-owned") {
      if (failed.length === 0 && confirmed.length > 0) {
        root.showToast("▶ Thawed " + label + " (" + confirmed.length + (confirmed.length === 1 ? " PID" : " PIDs") + ")")
      } else if (failed.length > 0) {
        root.showToast("▶ Thawed " + confirmed.length + " · " + failed.length + " still frozen (retry)")
      } else {
        root.showToast("No Atlas-frozen apps")
      }
    } else if (action === "cont") {
      var unconfirmed = 0
      for (var s = 0; s < sent.length; s++) {
        if (!resolvedMap[sent[s]]) unconfirmed++
      }
      if (unconfirmed === 0) {
        root.showToast("▶ Thawed " + label + " (" + confirmed.length + (confirmed.length === 1 ? " PID" : " PIDs") + ")")
      } else {
        root.showToast("▶ Thawed " + confirmed.length + " · " + unconfirmed + " still frozen (retry)")
      }
    } else if (action === "term") {
      if (confirmed.length > 0 && failed.length === 0) {
        root.showToast("Sent SIGTERM to " + label + " (" + confirmed.length + " PIDs)")
      } else if (confirmed.length > 0) {
        root.showToast("Sent SIGTERM to " + confirmed.length + " PIDs (" + failed.length + " failed)")
      } else {
        root.showToast("Could not terminate " + label)
      }
    }

    root._atlasFrozenSpecs = nextFrozen
    root._hasPersistedFreezeActivity = (Object.keys(nextFrozen).length > 0 || root._hasQueuedStop())
    root.recomputeFrozenBadge()
    quickRefreshTimer.restart()
  }

  function recomputeFrozenBadge() {
    var ownedGroups = 0
    for (var i = 0; i < root.groups.length; i++) {
      if (root.groups[i].ownedFrozen) ownedGroups++
    }
    var trackedCount = Object.keys(root._atlasFrozenSpecs).length
    root.frozenGroupCount = Math.max(ownedGroups, trackedCount > 0 ? 1 : 0)
    root.syncStateFile()
  }

  Process {
    id: signalProc
    property var activeJob: null
    property string pendingStdin: ""
    property bool procExited: false
    property bool stdoutDone: false
    property int exitCodeVal: -1
    property string collectedText: ""
    stdinEnabled: true

    function finalizeIfReady(force) {
      if (activeJob === null) return
      if (!force && (!procExited || !stdoutDone)) return
      signalFinalizeFallback.stop()
      var job = activeJob
      var code = exitCodeVal
      var raw = collectedText.trim()
      activeJob = null
      pendingStdin = ""
      collectedText = ""
      procExited = false
      stdoutDone = false

      if (root._destroying) return

      var parsed = null
      if (code === 0 && raw.length > 0 && raw.length < root.maxProbeBytes) {
        try { parsed = JSON.parse(raw) } catch (e) {}
      }
      root._reconcileSignalOutcome(job, parsed)
      root._drainSignalQueue()
    }

    onStarted: {
      if (pendingStdin !== "") {
        write(pendingStdin)
        pendingStdin = ""
      }
      stdinEnabled = false
    }

    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: {
        signalProc.collectedText = String(text || "")
        signalProc.stdoutDone = true
        signalProc.finalizeIfReady(false)
      }
    }

    onExited: function (code) {
      signalProc.exitCodeVal = code
      signalProc.procExited = true
      signalProc.finalizeIfReady(false)
      if (signalProc.activeJob !== null) signalFinalizeFallback.restart()
    }
  }

  Timer {
    id: signalFinalizeFallback
    interval: 150
    repeat: false
    onTriggered: signalProc.finalizeIfReady(true)
  }

  Timer {
    id: quickRefreshTimer
    interval: 180
    onTriggered: root.triggerSample()
  }

  function toggleFreezeSelected() {
    var g = root.selectedGroup
    if (!g) return
    if (g.protectedFlag || g.targets.length === 0) {
      root.showToast("Protected system process (" + g.name + ") cannot be frozen")
      return
    }
    if (g.frozen) {
      var thawTargets = (g.frozenTargets && g.frozenTargets.length > 0) ? g.frozenTargets.slice() : g.targets.slice()
      for (var ti = 0; ti < g.targets.length; ti++) {
        if (root._atlasFrozenSpecs[g.targets[ti]]) thawTargets.push(g.targets[ti])
      }
      root.sendVerifiedSignal("cont", thawTargets, g.name)
    } else {
      root.sendVerifiedSignal("stop", g.targets, g.name)
    }
  }

  function thawAllFrozen() {
    if (root._destroying) return
    // Drop any queued (not-yet-started) stop jobs before thawing Atlas-owned freezes.
    var filtered = []
    for (var i = 0; i < root._signalQueue.length; i++) {
      if (root._signalQueue[i] && root._signalQueue[i].action !== "stop") {
        filtered.push(root._signalQueue[i])
      }
    }
    root._signalQueue = filtered

    var hasActiveStop = (signalProc.activeJob !== null && signalProc.activeJob.action === "stop")
    var hasOwned = Object.keys(root._atlasFrozenSpecs).length > 0
    if (!hasOwned && !hasActiveStop && !root._hasPersistedFreezeActivity && !ownedSyncProc.running) {
      root.showToast("No Atlas-frozen apps")
      return
    }
    // Runs via the FIFO signal queue so any active stop completes first, then
    // probe.py thaw-owned resumes only Atlas-owned processes and retains any
    // failed targets in owned-frozen.json for recovery.
    root._signalEpoch++
    var nextQ = root._signalQueue.slice()
    nextQ.push({ action: "thaw-owned", targets: [], label: "all Atlas-frozen apps" })
    root._signalQueue = nextQ
    root._drainSignalQueue()
  }

  function armOrKillSelected() {
    var g = root.selectedGroup
    if (!g) return
    if (g.protectedFlag || g.targets.length === 0) {
      root.showToast("Protected system process (" + g.name + ") cannot be killed")
      return
    }
    if (root.confirmKillKey !== g.key) {
      root.confirmKillKey = g.key
      killConfirmTimer.restart()
      root.showToast("Click Kill again (or press K) to SIGTERM " + g.name)
      return
    }
    root.confirmKillKey = ""
    killConfirmTimer.stop()
    // probe.py delivers SIGTERM + SIGCONT on the exact same pidfd handle when a
    // target is stopped, and recovery records clear only after confirmation.
    root.sendVerifiedSignal("term", g.targets, g.name)
  }

  function cycleSelection(delta) {
    var list = root.visibleGroupsForMetric()
    if (list.length === 0) return
    var cur = 0
    for (var i = 0; i < list.length; i++) {
      if (list[i].key === root.selectedKey) { cur = i; break }
    }
    var next = (cur + delta + list.length) % list.length
    root.selectedKey = list[next].key
    root.confirmKillKey = ""
    root.relayoutTiles()
  }

  function setMetric(m) {
    if (root.metric === m) return
    root.metric = m
    root.relayoutTiles()
  }

  function showToast(msg) {
    root.statusToast = String(msg || "")
    root.toastVisible = true
    toastTimer.restart()
  }

  function syncStateFile() {
    stateWriter.setText(JSON.stringify({
      frozenCount: root.frozenGroupCount,
      ramUsedGb: Math.round((root.memUsedMb / 1024.0) * 10) / 10,
      ramTotalGb: Math.round((root.memTotalMb / 1024.0) * 10) / 10,
      cpuPct: root.sysCpuPct
    }))
  }

  Timer {
    id: toastTimer
    interval: 2600
    onTriggered: root.toastVisible = false
  }

  Timer {
    id: killConfirmTimer
    interval: 3200
    onTriggered: root.confirmKillKey = ""
  }

  // -------------------------------------------------------------------------
  // Overlay Window UI
  // -------------------------------------------------------------------------

  PanelWindow {
    id: overlayWin
    screen: root._activeScreen
    visible: root.opened

    WlrLayershell.namespace: "omarchy-atlas"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: root.opened ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None
    exclusionMode: ExclusionMode.Ignore
    color: "transparent"
    anchors { top: true; bottom: true; left: true; right: true }

    // Click-outside scrim
    Rectangle {
      anchors.fill: parent
      color: root.scrimColor
      MouseArea {
        anchors.fill: parent
        onClicked: root.close()
      }
    }

    FocusScope {
      anchors.fill: parent
      focus: root.opened

      Keys.onPressed: function (event) {
        if (event.key === Qt.Key_Escape) {
          root.close()
          event.accepted = true
        } else if (event.key === Qt.Key_1) {
          root.setMetric("ram"); event.accepted = true
        } else if (event.key === Qt.Key_2) {
          root.setMetric("cpu"); event.accepted = true
        } else if (event.key === Qt.Key_3) {
          root.setMetric("gpu"); event.accepted = true
        } else if (event.key === Qt.Key_4) {
          root.setMetric("io"); event.accepted = true
        } else if (event.key === Qt.Key_Tab || event.key === Qt.Key_Right || event.key === Qt.Key_Down) {
          root.cycleSelection(1); event.accepted = true
        } else if (event.key === Qt.Key_Backtab || event.key === Qt.Key_Left || event.key === Qt.Key_Up) {
          root.cycleSelection(-1); event.accepted = true
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          root.focusSelected(); event.accepted = true
        } else if (event.key === Qt.Key_F) {
          root.toggleFreezeSelected(); event.accepted = true
        } else if (event.key === Qt.Key_T) {
          root.thawAllFrozen(); event.accepted = true
        } else if (event.key === Qt.Key_K) {
          root.armOrKillSelected(); event.accepted = true
        } else if (event.key === Qt.Key_Space) {
          root.paused = !root.paused
          root.showToast(root.paused ? "Paused live sampling" : "Resumed live sampling")
          event.accepted = true
        }
      }

      // Main glass deck centered inside usable screen bounds
      readonly property real usableW: Math.max(640, parent.width - root.barLeft - root.barRight - 56)
      readonly property real usableH: Math.max(460, parent.height - root.barTop - root.barBottom - 56)
      readonly property real deckW: Math.min(1380, usableW * 0.90)
      readonly property real deckH: Math.min(820, usableH * 0.88)

      Rectangle {
        id: deckShadowCaster
        x: deck.x; y: deck.y; width: deck.width; height: deck.height
        radius: 16
        color: root.bgColor
        layer.enabled: true
        visible: false
      }

      MultiEffect {
        anchors.fill: deckShadowCaster
        source: deckShadowCaster
        shadowEnabled: true
        shadowBlur: 0.9
        shadowVerticalOffset: 14
        shadowOpacity: root.isLightTheme ? 0.25 : 0.65
        shadowColor: "#000000"
      }

      Rectangle {
        id: deck
        x: root.barLeft + (parent.width - root.barLeft - root.barRight - width) / 2
        y: root.barTop + (parent.height - root.barTop - root.barBottom - height) / 2
        width: parent.deckW
        height: parent.deckH
        radius: 16
        color: Qt.rgba(root.bgColor.r, root.bgColor.g, root.bgColor.b, 0.96)
        border.width: 1.5
        border.color: Qt.rgba(root.borderColor.r, root.borderColor.g, root.borderColor.b, 0.72)

        // Absorb clicks so they don't hit the dismiss scrim
        MouseArea { anchors.fill: parent; onClicked: {} }

        // ---- Header Strip ----
        Item {
          id: headerBar
          anchors.top: parent.top
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.margins: 16
          height: 36

          // Left: Brand + System Vitals
          Row {
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            spacing: 10

            // Mini treemap emblem
            Item {
              width: 18; height: 15
              anchors.verticalCenter: parent.verticalCenter
              Rectangle { x: 0; y: 0; width: 9; height: 15; radius: 2.5; color: root.accentColor }
              Rectangle { x: 11; y: 0; width: 7; height: 8; radius: 2; color: root.fgColor; opacity: 0.85 }
              Rectangle { x: 11; y: 10; width: 7; height: 5; radius: 1.5; color: root.fgColor; opacity: 0.42 }
            }

            Text {
              anchors.verticalCenter: parent.verticalCenter
              text: "Atlas"
              textFormat: Text.PlainText
              color: root.fgColor
              font.family: root.uiFont
              font.pixelSize: 16
              font.weight: Font.Bold
            }

            Rectangle {
              width: 1; height: 16
              anchors.verticalCenter: parent.verticalCenter
              color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.16)
            }

            Text {
              anchors.verticalCenter: parent.verticalCenter
              text: {
                var parts = []
                if (root.memTotalMb > 0) parts.push((root.memUsedMb / 1024).toFixed(1) + " / " + (root.memTotalMb / 1024).toFixed(0) + " GB RAM")
                parts.push(root.sysCpuPct + "% CPU")
                if (root.cpuTempC !== null) parts.push(Math.round(root.cpuTempC) + "°C")
                if (root.batteryWatts !== null) parts.push(root.batteryWatts.toFixed(1) + " W")
                return parts.join("  ·  ")
              }
              textFormat: Text.PlainText
              color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.72)
              font.family: root.uiFont
              font.pixelSize: 12
            }
          }

          // Right: Mode Tabs + Thaw All + Pause + Close
          Row {
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: 6

            MetricTabBtn {
              label: "1  RAM"
              sub: root.memTotalMb > 0 ? ((root.memUsedMb / 1024).toFixed(1) + "G") : ""
              active: root.metric === "ram"
              onTriggered: root.setMetric("ram")
            }
            MetricTabBtn {
              label: "2  CPU"
              sub: root.sysCpuPct + "%"
              active: root.metric === "cpu"
              onTriggered: root.setMetric("cpu")
            }
            MetricTabBtn {
              label: "3  GPU"
              sub: root.formatMb(root.totalGpuMb)
              active: root.metric === "gpu"
              onTriggered: root.setMetric("gpu")
            }
            MetricTabBtn {
              label: "4  I/O"
              sub: root.totalIoMbs >= 0.1 ? (root.totalIoMbs.toFixed(1) + "M/s") : "idle"
              active: root.metric === "io"
              onTriggered: root.setMetric("io")
            }

            Rectangle {
              visible: root.frozenGroupCount > 0
              height: 30
              width: thawTxt.implicitWidth + 18
              radius: 8
              color: Qt.rgba(root.frozenColor.r, root.frozenColor.g, root.frozenColor.b, 0.20)
              border.width: 1
              border.color: root.frozenColor

              Text {
                id: thawTxt
                anchors.centerIn: parent
                text: "❄ Thaw All (" + root.frozenGroupCount + ")"
                textFormat: Text.PlainText
                color: root.frozenColor
                font.family: root.uiFont
                font.pixelSize: 11
                font.weight: Font.DemiBold
              }

              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: root.thawAllFrozen()
              }
            }

            // Crisp monochrome Live / Paused toggle pill (no emoji font fallback)
            Rectangle {
              height: 30
              width: livePillRow.implicitWidth + 16
              radius: 8
              color: root.paused
                ? Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.18)
                : "transparent"
              border.width: 1
              border.color: root.paused
                ? root.accentColor
                : Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.18)

              Row {
                id: livePillRow
                anchors.centerIn: parent
                spacing: 5

                Rectangle {
                  width: 6; height: 6; radius: 3
                  anchors.verticalCenter: parent.verticalCenter
                  color: root.paused ? Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.45) : root.accentColor
                }

                Text {
                  anchors.verticalCenter: parent.verticalCenter
                  text: root.paused ? "Paused" : "Live"
                  textFormat: Text.PlainText
                  color: root.fgColor
                  font.family: root.uiFont
                  font.pixelSize: 11
                  font.weight: Font.Medium
                }
              }

              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                  root.paused = !root.paused
                  root.showToast(root.paused ? "Paused live sampling" : "Resumed live sampling")
                }
              }
            }

            // Close button
            Rectangle {
              height: 30
              width: 30
              radius: 8
              color: closeMouse.containsMouse ? Qt.rgba(root.urgentColor.r, root.urgentColor.g, root.urgentColor.b, 0.24) : "transparent"
              border.width: 1
              border.color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.18)

              Text {
                anchors.centerIn: parent
                text: "×"
                textFormat: Text.PlainText
                color: closeMouse.containsMouse ? root.urgentColor : root.fgColor
                font.pixelSize: 15
              }

              MouseArea {
                id: closeMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.close()
              }
            }
          }
        }

        // Divider
        Rectangle {
          id: headerDivider
          anchors.top: headerBar.bottom
          anchors.topMargin: 12
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.leftMargin: 16
          anchors.rightMargin: 16
          height: 1
          color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.12)
        }

        // ---- Body: Left 68% Squarified Treemap + Right 32% Live Inspector ----
        Item {
          id: bodyArea
          anchors.top: headerDivider.bottom
          anchors.bottom: footerBar.top
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.margins: 16
          anchors.bottomMargin: 10

          readonly property real inspectorW: Math.min(370, Math.max(290, width * 0.30))

          // Left: Animated Squarified Treemap Canvas
          Rectangle {
            id: treemapFrame
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            anchors.left: parent.left
            anchors.right: inspectorPanel.left
            anchors.rightMargin: 14
            radius: 12
            color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, root.isLightTheme ? 0.04 : 0.03)
            border.width: 1
            border.color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.11)
            clip: true

            Item {
              id: treemapCanvas
              anchors.fill: parent
              onWidthChanged: root.relayoutTiles()
              onHeightChanged: root.relayoutTiles()
            }

            Text {
              visible: root.groups.length === 0
              anchors.centerIn: parent
              text: "Sampling live system telemetry…"
              textFormat: Text.PlainText
              color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.55)
              font.family: root.uiFont
              font.pixelSize: 13
            }
          }

          // Right: Live Window Inspector + Actions
          Rectangle {
            id: inspectorPanel
            anchors.top: parent.top
            anchors.bottom: parent.bottom
            anchors.right: parent.right
            width: bodyArea.inspectorW
            radius: 12
            color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, root.isLightTheme ? 0.045 : 0.035)
            border.width: 1
            border.color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.12)

            Item {
              anchors.fill: parent
              anchors.margins: 14

              // Top block: App name + title + badges
              Column {
                id: inspHeader
                anchors.top: parent.top
                anchors.left: parent.left
                anchors.right: parent.right
                spacing: 4

                Row {
                  width: parent.width
                  spacing: 6

                  Text {
                    width: Math.max(40, parent.width - (inspWsBadge.visible ? inspWsBadge.width + 6 : 0))
                    anchors.verticalCenter: parent.verticalCenter
                    text: root.selectedGroup
                      ? ((root.selectedGroup.frozen ? "❄ " : "") + root.selectedGroup.name)
                      : "Select a block"
                    textFormat: Text.PlainText
                    color: (root.selectedGroup && root.selectedGroup.frozen) ? root.frozenColor : root.fgColor
                    font.family: root.uiFont
                    font.pixelSize: 16
                    font.weight: Font.Bold
                    elide: Text.ElideRight
                  }

                  Rectangle {
                    id: inspWsBadge
                    visible: root.selectedGroup !== null && root.selectedGroup.wsLabel !== ""
                    anchors.verticalCenter: parent.verticalCenter
                    width: inspWsTxt.implicitWidth + 12
                    height: 20
                    radius: 6
                    color: Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.16)
                    border.width: 1
                    border.color: Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.45)

                    Text {
                      id: inspWsTxt
                      anchors.centerIn: parent
                      text: root.selectedGroup ? root.selectedGroup.wsLabel : ""
                      textFormat: Text.PlainText
                      color: root.fgColor
                      font.family: root.uiFont
                      font.pixelSize: 10
                      font.weight: Font.DemiBold
                    }
                  }
                }

                Text {
                  width: parent.width
                  text: root.selectedGroup
                    ? (root.selectedGroup.title !== "" ? root.selectedGroup.title : (root.selectedGroup.pidCount + " process(es)"))
                    : ""
                  textFormat: Text.PlainText
                  color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.65)
                  font.family: root.uiFont
                  font.pixelSize: 11
                  elide: Text.ElideRight
                }
              }

              // Live ScreencopyView Window Preview (when selected group owns a Hyprland window)
              ClippingRectangle {
                id: previewFrame
                anchors.top: inspHeader.bottom
                anchors.topMargin: 12
                anchors.left: parent.left
                anchors.right: parent.right
                height: Math.min(186, Math.max(128, parent.height * 0.30))
                radius: 10
                color: Qt.rgba(root.bgColor.r, root.bgColor.g, root.bgColor.b, 0.92)
                border.width: 1
                border.color: (root.selectedGroup && root.selectedGroup.frozen)
                  ? root.frozenColor
                  : Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.18)

                Item {
                  anchors.fill: parent
                  clip: true

                  ScreencopyView {
                    id: previewScv
                    visible: root.selectedToplevel !== null
                    captureSource: root.selectedToplevel
                    live: root.opened && root.selectedToplevel !== null && !(root.selectedGroup && root.selectedGroup.frozen)
                    paintCursor: false
                    readonly property real aspect: (sourceSize.width > 0 && sourceSize.height > 0)
                      ? (sourceSize.width / sourceSize.height) : 1.6
                    width: (parent.width / Math.max(1, parent.height)) > aspect ? (parent.height * aspect) : parent.width
                    height: width / Math.max(0.2, aspect)
                    anchors.centerIn: parent
                  }

                  // Clean fallback card for headless / background processes
                  Column {
                    visible: root.selectedToplevel === null
                    anchors.centerIn: parent
                    spacing: 6
                    width: parent.width - 24

                    Text {
                      anchors.horizontalCenter: parent.horizontalCenter
                      text: root.selectedGroup && root.selectedGroup.protectedFlag
                        ? "Protected System Service"
                        : "Background Process Group"
                      textFormat: Text.PlainText
                      color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.78)
                      font.family: root.uiFont
                      font.pixelSize: 12
                      font.weight: Font.Medium
                    }

                    Text {
                      anchors.horizontalCenter: parent.horizontalCenter
                      text: root.selectedGroup
                        ? (root.selectedGroup.pidCount + (root.selectedGroup.pidCount === 1 ? " active PID" : " active PIDs")
                           + (root.selectedGroup.ports.length > 0 ? (" · ports :" + root.selectedGroup.ports.join(", :")) : ""))
                        : ""
                      textFormat: Text.PlainText
                      color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.55)
                      font.family: root.uiFont
                      font.pixelSize: 11
                    }
                  }

                  // Top-left live/frozen pill on window preview
                  Rectangle {
                    visible: root.selectedToplevel !== null
                    anchors.top: parent.top
                    anchors.left: parent.left
                    anchors.margins: 7
                    width: prevPillRow.implicitWidth + 12
                    height: 18
                    radius: 5
                    color: Qt.rgba(root.bgColor.r, root.bgColor.g, root.bgColor.b, 0.82)

                    Row {
                      id: prevPillRow
                      anchors.centerIn: parent
                      spacing: 5
                      Rectangle {
                        width: 6; height: 6; radius: 3
                        anchors.verticalCenter: parent.verticalCenter
                        color: (root.selectedGroup && root.selectedGroup.frozen) ? root.frozenColor : root.accentColor
                      }
                      Text {
                        anchors.verticalCenter: parent.verticalCenter
                        text: (root.selectedGroup && root.selectedGroup.frozen) ? "FROZEN" : "LIVE PREVIEW"
                        textFormat: Text.PlainText
                        color: root.fgColor
                        font.family: root.uiFont
                        font.pixelSize: 9
                        font.weight: Font.DemiBold
                      }
                    }
                  }
                }
              }

              // 2x2 Live Stats Grid
              Grid {
                id: statsGrid
                anchors.top: previewFrame.bottom
                anchors.topMargin: 12
                anchors.left: parent.left
                anchors.right: parent.right
                columns: 2
                columnSpacing: 8
                rowSpacing: 8

                readonly property real cellW: (width - columnSpacing) / 2

                StatBox {
                  width: statsGrid.cellW
                  label: "RAM (PSS)"
                  value: root.selectedGroup ? root.formatMb(root.selectedGroup.ramMb) : "—"
                }
                StatBox {
                  width: statsGrid.cellW
                  label: "CPU"
                  value: root.selectedGroup
                    ? (root.selectedGroup.frozen ? "0.0% (frozen)" : root.selectedGroup.cpuPct.toFixed(1) + "%")
                    : "—"
                  highlight: !!(root.selectedGroup && root.selectedGroup.frozen)
                }
                StatBox {
                  width: statsGrid.cellW
                  label: "GPU Memory"
                  value: root.selectedGroup
                    ? (root.formatMb(root.selectedGroup.gpuMb) + (root.selectedGroup.gpuPct >= 1 ? (" · " + Math.round(root.selectedGroup.gpuPct) + "%") : ""))
                    : "—"
                }
                StatBox {
                  width: statsGrid.cellW
                  label: "Disk I/O"
                  value: root.selectedGroup ? root.formatIo(root.selectedGroup.ioMbs, root.selectedGroup.ioTotalMb) : "—"
                }
              }

              // Listening Ports + Top Processes list
              Column {
                anchors.top: statsGrid.bottom
                anchors.topMargin: 12
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.bottom: actionRow.top
                anchors.bottomMargin: 10
                spacing: 5
                clip: true

                Text {
                  width: parent.width
                  visible: root.selectedGroup !== null && root.selectedGroup.ports.length > 0
                  text: root.selectedGroup && root.selectedGroup.ports.length > 0
                    ? ("Ports:  :" + root.selectedGroup.ports.join("  :"))
                    : ""
                  textFormat: Text.PlainText
                  color: root.accentColor
                  font.family: root.uiFont
                  font.pixelSize: 11
                  font.weight: Font.Medium
                  elide: Text.ElideRight
                }

                Text {
                  text: root.selectedGroup
                    ? ("TOP PROCESSES (" + root.selectedGroup.pidCount + " TOTAL)")
                    : "TOP PROCESSES"
                  textFormat: Text.PlainText
                  color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.50)
                  font.family: root.uiFont
                  font.pixelSize: 10
                  font.weight: Font.DemiBold
                }

                Repeater {
                  model: root.selectedGroup ? root.selectedGroup.topProcs : []
                  delegate: Item {
                    required property var modelData
                    width: parent.width
                    height: 20

                    Text {
                      anchors.left: parent.left
                      anchors.right: procMemTxt.left
                      anchors.rightMargin: 8
                      anchors.verticalCenter: parent.verticalCenter
                      text: (modelData.stopped ? "❄ " : "") + modelData.comm + "  #" + modelData.pid
                      textFormat: Text.PlainText
                      color: modelData.stopped ? root.frozenColor : Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.84)
                      font.family: root.uiFont
                      font.pixelSize: 11
                      elide: Text.ElideRight
                    }

                    Text {
                      id: procMemTxt
                      anchors.right: parent.right
                      anchors.verticalCenter: parent.verticalCenter
                      text: root.formatMb(modelData.ramMb)
                      textFormat: Text.PlainText
                      color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.62)
                      font.family: root.uiFont
                      font.pixelSize: 11
                    }
                  }
                }
              }

              // Bottom Action Buttons: Focus / Freeze / Kill
              Row {
                id: actionRow
                anchors.bottom: parent.bottom
                anchors.left: parent.left
                anchors.right: parent.right
                height: 34
                spacing: 8

                readonly property real btnW: (width - 16) / 3
                readonly property bool canSignal: root.selectedGroup !== null
                  && !root.selectedGroup.protectedFlag
                  && root.selectedGroup.targets.length > 0
                readonly property bool canFocus: root.selectedGroup !== null && root.selectedGroup.windowAddress !== ""

                // Focus Window
                Rectangle {
                  width: actionRow.btnW; height: 34; radius: 8
                  opacity: actionRow.canFocus ? 1.0 : 0.40
                  color: focusBtnMouse.containsMouse && actionRow.canFocus
                    ? Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.22)
                    : Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.08)
                  border.width: 1
                  border.color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.18)

                  Text {
                    anchors.centerIn: parent
                    text: "↗ Focus"
                    textFormat: Text.PlainText
                    color: root.fgColor
                    font.family: root.uiFont
                    font.pixelSize: 12
                    font.weight: Font.Medium
                  }
                  MouseArea {
                    id: focusBtnMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: actionRow.canFocus ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: root.focusSelected()
                  }
                }

                // Freeze / Thaw
                Rectangle {
                  width: actionRow.btnW; height: 34; radius: 8
                  opacity: actionRow.canSignal ? 1.0 : 0.40
                  readonly property bool isFrozen: !!(root.selectedGroup && root.selectedGroup.frozen)
                  color: !actionRow.canSignal
                    ? Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.06)
                    : (isFrozen
                        ? Qt.rgba(root.frozenColor.r, root.frozenColor.g, root.frozenColor.b, freezeBtnMouse.containsMouse ? 0.34 : 0.24)
                        : Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, freezeBtnMouse.containsMouse ? 0.34 : 0.22))
                  border.width: 1
                  border.color: !actionRow.canSignal
                    ? Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.14)
                    : (isFrozen ? root.frozenColor : root.accentColor)

                  Text {
                    anchors.centerIn: parent
                    text: parent.isFrozen ? "▶ Thaw" : "❄ Freeze"
                    textFormat: Text.PlainText
                    color: parent.isFrozen ? root.frozenColor : root.fgColor
                    font.family: root.uiFont
                    font.pixelSize: 12
                    font.weight: Font.DemiBold
                  }
                  MouseArea {
                    id: freezeBtnMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: actionRow.canSignal ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: root.toggleFreezeSelected()
                  }
                }

                // Two-step Kill
                Rectangle {
                  width: actionRow.btnW; height: 34; radius: 8
                  opacity: actionRow.canSignal ? 1.0 : 0.40
                  readonly property bool armed: root.selectedGroup !== null && root.confirmKillKey === root.selectedGroup.key
                  color: armed
                    ? Qt.rgba(root.urgentColor.r, root.urgentColor.g, root.urgentColor.b, 0.32)
                    : (killBtnMouse.containsMouse && actionRow.canSignal
                        ? Qt.rgba(root.urgentColor.r, root.urgentColor.g, root.urgentColor.b, 0.18)
                        : Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.08))
                  border.width: 1
                  border.color: armed || (killBtnMouse.containsMouse && actionRow.canSignal)
                    ? root.urgentColor
                    : Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.18)

                  Text {
                    anchors.centerIn: parent
                    text: parent.armed ? "Confirm?" : "× Kill"
                    textFormat: Text.PlainText
                    color: (parent.armed || actionRow.canSignal) ? root.urgentColor : root.fgColor
                    font.family: root.uiFont
                    font.pixelSize: 12
                    font.weight: parent.armed ? Font.Bold : Font.Medium
                  }
                  MouseArea {
                    id: killBtnMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: actionRow.canSignal ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: root.armOrKillSelected()
                  }
                }
              }
            }
          }
        }

        // ---- Footer Bar: Keyboard Legend + Live Status Toast ----
        Item {
          id: footerBar
          anchors.bottom: parent.bottom
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.leftMargin: 16
          anchors.rightMargin: 16
          anchors.bottomMargin: 12
          height: 22

          Text {
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            text: "1-4 switch metric  ·  Enter focus  ·  F / right-click freeze  ·  T thaw all  ·  K kill  ·  Space pause  ·  Esc close"
            textFormat: Text.PlainText
            color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.50)
            font.family: root.uiFont
            font.pixelSize: 11
          }

          Text {
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            visible: root.toastVisible && root.statusToast !== ""
            text: root.statusToast
            textFormat: Text.PlainText
            color: root.accentColor
            font.family: root.uiFont
            font.pixelSize: 11
            font.weight: Font.Medium
          }
        }
      }
    }
  }

  // ---- Helper UI Components ----
  component MetricTabBtn: Rectangle {
    id: tabBtn
    property string label: ""
    property string sub: ""
    property bool active: false
    signal triggered()

    height: 30
    width: tabRow.implicitWidth + 18
    radius: 8
    color: active
      ? Qt.rgba(root.accentColor.r, root.accentColor.g, root.accentColor.b, 0.24)
      : (tabMouse.containsMouse ? Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.08) : "transparent")
    border.width: 1
    border.color: active
      ? root.accentColor
      : Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.16)
    Behavior on color { ColorAnimation { duration: 120 } }

    Row {
      id: tabRow
      anchors.centerIn: parent
      spacing: 6

      Text {
        anchors.verticalCenter: parent.verticalCenter
        text: tabBtn.label
        textFormat: Text.PlainText
        color: tabBtn.active ? root.fgColor : Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.72)
        font.family: root.uiFont
        font.pixelSize: 11
        font.weight: tabBtn.active ? Font.DemiBold : Font.Medium
      }
      Text {
        visible: tabBtn.sub !== ""
        anchors.verticalCenter: parent.verticalCenter
        text: tabBtn.sub
        textFormat: Text.PlainText
        color: tabBtn.active ? root.accentColor : Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.50)
        font.family: root.uiFont
        font.pixelSize: 10
      }
    }

    MouseArea {
      id: tabMouse
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: tabBtn.triggered()
    }
  }

  component StatBox: Rectangle {
    id: statBox
    property string label: ""
    property string value: ""
    property bool highlight: false

    height: 52
    radius: 8
    color: Qt.rgba(root.bgColor.r, root.bgColor.g, root.bgColor.b, 0.65)
    border.width: 1
    border.color: statBox.highlight
      ? root.frozenColor
      : Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.12)

    Column {
      anchors.verticalCenter: parent.verticalCenter
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.leftMargin: 10
      anchors.rightMargin: 10
      spacing: 2

      Text {
        width: parent.width
        text: statBox.label
        textFormat: Text.PlainText
        color: Qt.rgba(root.fgColor.r, root.fgColor.g, root.fgColor.b, 0.55)
        font.family: root.uiFont
        font.pixelSize: 10
      }

      Text {
        width: parent.width
        text: statBox.value
        textFormat: Text.PlainText
        color: statBox.highlight ? root.frozenColor : root.fgColor
        font.family: root.uiFont
        font.pixelSize: 13
        font.weight: Font.DemiBold
        elide: Text.ElideRight
      }
    }
  }
}
