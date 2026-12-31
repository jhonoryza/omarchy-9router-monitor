import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Compact icon-only bar widget for the 9Router dashboard.
//
// One 27px slot, the same width as the shell's other bar icons: a custom
// four-point spark mark. Idle is calm and static in the bar foreground; while
// a request is in flight the spark lights up in the theme accent with a
// pulsing glow and a thin orbiting arc; an expired session shows the urgent
// colour; connecting/offline dims the mark. Left-click opens the popup
// (30-day token usage, per-model breakdown, login), right-click opens the
// dashboard, middle-click refreshes.
BarWidget {
  id: root
  moduleName: "jhonoryza.9router"

  // Resolved at runtime from moduleName — the bar overwrites moduleName with
  // the shell.json entry id (e.g. vm.9router), and the service registry is
  // keyed by that same installed id.
  readonly property string pluginId: root.moduleName
  property var svc: null

  function bindService() {
    if (root.svc) {
      pushSettings()
      return true
    }
    var host = root.bar && root.bar.shell ? root.bar.shell : null
    if (!host || typeof host.serviceFor !== "function") return false
    // The installed id (shell.json entry) is the registry key; fall back to
    // the upstream id for checkouts still installed under the old name.
    var candidates = [root.pluginId, "jhonoryza.9router", "vm.9router"]
    for (var i = 0; i < candidates.length; i++) {
      var s = host.serviceFor(candidates[i])
      if (s) {
        root.svc = s
        pushSettings()
        injectPanel()
        bindRetry.stop()
        return true
      }
    }
    // Service is created async after the manifest scan — retry instead of
    // staying unbound forever.
    bindRetry.restart()
    return false
  }

  function defaultBaseUrl() {
    return "http://localhost:20128"
  }

  function defaultHost() { return "localhost" }
  function defaultPort() { return 20128 }

  // Host/port are the editable connection fields in the panel; baseUrl stays
  // as the legacy fallback so existing shell.json entries keep working.
  function parseBaseUrl(url) {
    var s = String(url || "").trim().replace(/\/+$/, "")
    var m = s.match(/^(https?):\/\/([^\/:]+)(?::(\d+))?$/)
    if (!m) return null
    return { scheme: m[1], host: m[2], port: m[3] || "" }
  }

  function resolveBaseUrl() {
    var host = String(setting("dashboardHost", defaultHost()) || "").trim()
    if (host === "") host = defaultHost()
    var portRaw = setting("dashboardPort", defaultPort())
    var port = String(portRaw === undefined || portRaw === null || portRaw === "" ? defaultPort() : portRaw).trim()
    if (host !== "" && port !== "") {
      var scheme = "http"
      var legacy = parseBaseUrl(setting("baseUrl", ""))
      if (legacy) scheme = legacy.scheme
      return scheme + "://" + host + ":" + port
    }
    return String(setting("baseUrl", defaultBaseUrl()) || defaultBaseUrl())
  }

  function persistConnection(host, port, baseUrl) {
    if (!root.bar || !root.bar.shell || typeof root.bar.shell.updateEntryInline !== "function") return
    var entry = { id: root.moduleName }
    var current = root.settings || {}
    for (var k in current) if (k !== "id") entry[k] = current[k]
    entry["dashboardHost"] = host
    entry["dashboardPort"] = port
    entry["baseUrl"] = baseUrl
    root.settings = entry
    root.bar.shell.updateEntryInline(root.moduleName, entry)
  }

  function pushSettings() {
    if (!root.svc) return
    var next = root.resolveBaseUrl()
    if (next !== root.svc.baseUrl && typeof root.svc.setConnection === "function") root.svc.setConnection(next)
    else root.svc.baseUrl = next
    var secs = parseInt(setting("refreshSeconds", 5), 10)
    root.svc.refreshSeconds = isFinite(secs) ? Math.max(2, Math.min(120, secs)) : 5
    var remember = setting("rememberPassword", true)
    root.svc.rememberPassword = remember === true || String(remember) === "true"
  }

  function injectPanel() {
    var target = panelLoader.item
    if (!target) return
    if ("bar" in target) target.bar = root.bar
    if ("settings" in target) target.settings = root.settings
    if ("anchorItem" in target) target.anchorItem = button
    if ("hostWidget" in target) target.hostWidget = root
    if ("service" in target) target.service = root.svc
  }

  function refresh() {
    if (root.svc && typeof root.svc.refresh === "function") root.svc.refresh()
    else bindService()
  }

  function togglePanel() {
    if (panelLoader.item && panelLoader.item.toggle) panelLoader.item.toggle()
  }

  function openDashboard() {
    if (root.svc && typeof root.svc.openDashboard === "function") root.svc.openDashboard()
    else Qt.openUrlExternally(root.resolveBaseUrl() + "/dashboard/usage")
  }

  // Shape contract for shell.summon/hide/toggle routing.
  readonly property bool opened: panelLoader.item ? panelLoader.item.opened === true : false

  function open() {
    if (panelLoader.item && panelLoader.item.openFromHotkey) panelLoader.item.openFromHotkey()
  }

  function close() {
    if (panelLoader.item && panelLoader.item.close) panelLoader.item.close()
  }

  readonly property bool popoutSwitchClosing: panelLoader.item ? panelLoader.item.popoutSwitchClosing === true : false

  function closeForPopoutSwitch() {
    if (panelLoader.item) panelLoader.item.closeForPopoutSwitch()
  }

  // ---- read-outs (null-safe until the service binds) -------------------------
  readonly property bool busy: root.svc ? root.svc.hasActivity : false
  readonly property bool expired: root.svc ? root.svc.auth === "expired" : false
  readonly property bool booting: root.svc ? root.svc.auth === "unknown" : true
  readonly property bool offline: root.svc ? String(root.svc.errorText || "") !== "" : false
  readonly property string modelName: root.svc ? String(root.svc.displayModel || "") : ""
  readonly property string providerName: {
    if (!root.svc) return ""
    if (root.svc.hasActivity) return String(root.svc.currentProvider || "")
    return String(root.svc.lastProvider || "")
  }

  readonly property color idleColor: root.bar ? root.bar.barForeground : Commons.Color.foreground
  readonly property color busyColor: Qt.lighter(Commons.Color.accent, 1.35)
  readonly property color alertColor: Commons.Color.urgent
  readonly property color iconColor: root.expired ? root.alertColor : (root.busy ? root.busyColor : root.idleColor)

  readonly property string tooltipText: {
    if (root.expired) return "9Router session expired — click to log in"
    if (root.busy) {
      var s = "Request in flight"
      if (root.modelName !== "") s += ": " + root.modelName
      if (root.providerName !== "") s += " (" + root.providerName + ")"
      return s
    }
    if (root.modelName !== "") {
      var t = "Last model: " + root.modelName
      if (root.providerName !== "") t += " (" + root.providerName + ")"
      if (root.svc && root.svc.lastFetchText !== "") t += " · updated " + root.svc.lastFetchText
      return t
    }
    if (root.svc && root.svc.errorText !== "") return "9Router: " + root.svc.errorText
    return "9Router: no requests seen yet"
  }

  onBarChanged: { bindService(); injectPanel() }
  onSettingsChanged: pushSettings()

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Component.onCompleted: bindService()

  // ---- in-flight glow behind the icon ---------------------------------------
  Rectangle {
    id: glow
    anchors.centerIn: parent
    width: 24
    height: 24
    radius: width / 2
    visible: root.busy
    opacity: 0.5
    scale: 1.0
    gradient: Gradient {
      GradientStop { position: 0.0; color: Util.alpha(root.busyColor, 0.6) }
      GradientStop { position: 0.55; color: Util.alpha(root.busyColor, 0.22) }
      GradientStop { position: 1.0; color: Util.alpha(root.busyColor, 0.0) }
    }

    SequentialAnimation on opacity {
      running: root.busy && !Style.reduceMotion
      loops: Animation.Infinite
      NumberAnimation { from: 0.35; to: 0.85; duration: 650; easing.type: Easing.InOutQuad }
      NumberAnimation { from: 0.85; to: 0.35; duration: 650; easing.type: Easing.InOutQuad }
    }
    SequentialAnimation on scale {
      running: root.busy && !Style.reduceMotion
      loops: Animation.Infinite
      NumberAnimation { from: 0.85; to: 1.15; duration: 650; easing.type: Easing.InOutQuad }
      NumberAnimation { from: 1.15; to: 0.85; duration: 650; easing.type: Easing.InOutQuad }
    }
  }

  // ---- orbiting arc while a request is in flight -----------------------------
  Canvas {
    id: orbit
    anchors.centerIn: parent
    width: 20
    height: 20
    visible: root.busy
    rotation: 0
    renderStrategy: Canvas.Cooperative

    onPaint: {
      var ctx = getContext("2d")
      ctx.reset()
      var r = width / 2 - 1.3
      if (r <= 0) return
      ctx.beginPath()
      ctx.arc(width / 2, height / 2, r, 0, Math.PI * 1.3, false)
      ctx.lineWidth = 1.6
      ctx.lineCap = "round"
      ctx.strokeStyle = root.busyColor
      ctx.stroke()
    }

    Connections {
      target: root
      function onBusyColorChanged() { orbit.requestPaint() }
    }

    NumberAnimation on rotation {
      running: root.busy && !Style.reduceMotion
      loops: Animation.Infinite
      from: 0
      to: 360
      duration: 1200
      easing.type: Easing.Linear
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    dimmed: !root.busy && !root.expired && (root.booting || root.offline)
    iconComponent: Component {
      RouterIcon {
        iconSize: button.iconSize
        color: root.iconColor
      }
    }
    tooltipText: root.tooltipText
    onPressed: function(code) {
      if (code === Qt.RightButton) { root.openDashboard(); return }
      if (code === Qt.MiddleButton) { root.refresh(); return }
      root.togglePanel()
    }
  }

  // Retry binding until the async service creation catches up. Stops itself
  // on success; also re-fires injectPanel so the panel gets the service even
  // if it loaded first.
  Timer {
    id: bindRetry
    interval: 2000
    repeat: true
    running: root.svc === null
    onTriggered: {
      if (root.svc) { stop(); return }
      root.bindService()
    }
  }

  Loader {
    id: panelLoader
    active: true
    source: Qt.resolvedUrl("Panel.qml")
    visible: false
    onLoaded: {
      root.injectPanel()
      Qt.callLater(root.injectPanel)
    }
  }

  IpcHandler {
    target: "jhonoryza.9router"

    function refresh(): void { root.refresh() }
    function openDashboard(): void { root.openDashboard() }
  }
}
