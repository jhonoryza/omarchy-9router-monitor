import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui

// Popup for the 9Router monitor: live activity, last model, total token usage
// over the last 30 days with a per-model breakdown, and the password prompt
// when the dashboard session expires. The widget owns the anchor; the service
// owns the state — this file only renders and collects the password.
Panel {
  id: root
  moduleName: "jhonoryza.9router"
  ipcTarget: "jhonoryza.9router"
  manageIpc: false

  property var anchorItem: null
  property var hostWidget: null
  property var service: null
  readonly property var barIdentity: hostWidget || root

  property bool openedFromHotkey: false
  property string draftPassword: ""
  property bool showPassword: false
  property string draftHost: "localhost"
  property string draftPort: "20128"
  property string connectionError: ""
  property string connectionStatus: ""

  function open() {
    openedFromHotkey = false
    setCenterHoverRevealSuppressed(false)
    root.controller.show()
    Qt.callLater(focusPasswordIfNeeded)
  }

  function openFromHotkey() {
    openedFromHotkey = true
    root.controller.show()
    Qt.callLater(function() {
      if (root.opened) setCenterHoverRevealSuppressed(true)
      focusPasswordIfNeeded()
    })
  }

  function close() {
    setCenterHoverRevealSuppressed(false)
    clearDraft()
    root.controller.hide()
  }

  function toggle() {
    if (root.opened) root.close()
    else root.openFromHotkey()
  }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.barIdentity, direction)
    return false
  }

  // Cosmetic only (hotkey-summon hover state) — must never throw: the
  // shell hands third-party panels a facade where this property is
  // readonly, and a throw here used to abort close() before hide() ran.
  function setCenterHoverRevealSuppressed(value) {
    try {
      if (root.bar && typeof root.bar.setCenterHoverRevealSuppressed === "function")
        root.bar.setCenterHoverRevealSuppressed(value)
      else if (root.bar && "centerHoverRevealSuppressed" in root.bar)
        root.bar.centerHoverRevealSuppressed = value
    } catch (e) {
    }
  }

  // ---- service read-outs (null-safe until the widget injects it) ------------
  readonly property bool expired: root.service ? root.service.auth === "expired" : false
  readonly property bool authed: root.service ? root.service.auth === "ok" : false
  readonly property bool busyLogin: root.service ? root.service.loggingIn : false
  readonly property bool hasActivity: root.service ? root.service.hasActivity : false
  readonly property var activeList: root.service ? root.service.activeRequests : []
  readonly property var usage: root.service ? root.service.usage30d : null
  readonly property bool hasUsage: root.usage !== null && root.usage !== undefined
  readonly property bool usageLoading: root.service ? root.service.usageLoading : false
  readonly property string usageError: root.service ? String(root.service.usageError || "") : ""
  readonly property string usageFetchText: root.service ? String(root.service.usageFetchText || "") : ""
  readonly property string loginErrorText: root.service ? String(root.service.loginError || "") : ""
  readonly property string serviceError: root.service ? String(root.service.errorText || "") : ""
  readonly property string baseUrl: root.service ? String(root.service.baseUrl || "") : ""
  readonly property bool rememberPassword: root.service ? root.service.rememberPassword : true
  readonly property string lastFetchText: root.service ? String(root.service.lastFetchText || "") : ""

  readonly property var usageRows: {
    if (!root.hasUsage) return []
    var u = root.usage
    var rows = [
      { label: "Input tokens", value: root.formatInt(u.inputTokens) },
      { label: "Output tokens", value: root.formatInt(u.outputTokens) },
      { label: "Cached input", value: root.formatInt(u.cachedTokens) + (root.cachedPercent(u) !== "" ? " · " + root.cachedPercent(u) : "") },
      { label: "Requests", value: root.formatInt(u.requests) + (u.requests > 0 ? " · " + Number(u.successRate).toFixed(1) + "% success" : "") },
      { label: "Est. cost", value: root.formatCost(u.cost) }
    ]
    return rows
  }

  // Per-model breakdown: top rows by total tokens, the rest summarized in a
  // "+N more models" line so a long tail cannot push the connection section
  // off the popup.
  readonly property int maxModelRows: 6
  readonly property var usageModels: {
    if (!root.hasUsage || !Array.isArray(root.usage.models)) return []
    return root.usage.models.slice(0, root.maxModelRows)
  }
  readonly property int hiddenModelCount: {
    if (!root.hasUsage || !Array.isArray(root.usage.models)) return 0
    return Math.max(0, root.usage.models.length - root.maxModelRows)
  }
  readonly property double hiddenModelTokens: {
    if (!root.hasUsage || !Array.isArray(root.usage.models)) return 0
    var sum = 0
    for (var i = root.maxModelRows; i < root.usage.models.length; i++) {
      sum += Number(root.usage.models[i].totalTokens) || 0
    }
    return sum
  }

  function formatInt(value) {
    var n = Math.round(Number(value) || 0)
    var negative = n < 0
    var digits = String(Math.abs(n))
    var out = ""
    while (digits.length > 3) {
      out = "," + digits.slice(-3) + out
      digits = digits.slice(0, -3)
    }
    return (negative ? "-" : "") + digits + out
  }

  function formatCompact(value) {
    var n = Number(value) || 0
    if (n >= 1e9) return (n / 1e9).toFixed(2) + "B"
    if (n >= 1e6) return (n / 1e6).toFixed(2) + "M"
    if (n >= 1e3) return (n / 1e3).toFixed(1) + "K"
    return String(Math.round(n))
  }

  function formatCost(value) {
    return "$" + (Number(value) || 0).toFixed(2)
  }

  function cachedPercent(u) {
    if (!u || !u.inputTokens) return ""
    var pct = Math.max(0, Math.min(100, (u.cachedTokens / u.inputTokens) * 100))
    return pct.toFixed(1) + "% of input"
  }

  function agoText(iso) {
    if (!iso) return ""
    var then = Date.parse(iso)
    if (isNaN(then)) return ""
    var secs = Math.max(0, Math.floor((Date.now() - then) / 1000))
    if (secs < 10) return "just now"
    if (secs < 60) return secs + "s ago"
    var mins = Math.floor(secs / 60)
    if (mins < 60) return mins + "m ago"
    var hours = Math.floor(mins / 60)
    if (hours < 24) return hours + "h ago"
    return Math.floor(hours / 24) + "d ago"
  }

  function modelMetaText(m) {
    if (!m) return ""
    var bits = []
    if (m.provider) bits.push(String(m.provider))
    bits.push(root.formatInt(m.requests) + " req")
    if (Number(m.avgSpeed) > 0) bits.push(Number(m.avgSpeed).toFixed(1) + " tok/s")
    if (m.lastUsed) {
      var ago = root.agoText(m.lastUsed)
      if (ago) bits.push(ago)
    }
    return bits.join(" · ")
  }

  function modelTokenText(m) {
    if (!m) return ""
    return "in " + root.formatInt(m.inputTokens) + " · out " + root.formatInt(m.outputTokens) + " · cached " + root.formatInt(m.cachedTokens)
  }

  function focusPasswordIfNeeded() {
    if (root.opened && root.expired && !root.busyLogin) passwordField.forceActiveFocus()
  }

  function clearDraft() {
    root.draftPassword = ""
    root.showPassword = false
    if (passwordField) passwordField.text = ""
  }

  function syncConnectionDraft() {
    var host = "localhost"
    var port = "20128"
    var parsed = root.parseBaseUrl(root.baseUrl)
    if (parsed) {
      if (parsed.host !== "") host = parsed.host
      if (parsed.port !== "") port = parsed.port
    }
    if (hostWidget && hostWidget.setting) {
      var h = hostWidget.setting("dashboardHost", "")
      var p = hostWidget.setting("dashboardPort", "")
      if (String(h === undefined || h === null ? "" : h).trim() !== "") host = String(h).trim()
      if (String(p === undefined || p === null ? "" : p).trim() !== "") port = String(p).trim()
    }
    root.draftHost = host
    root.draftPort = port
    root.connectionError = ""
    if (hostField) hostField.text = host
    if (portField) portField.text = port
  }

  function parseBaseUrl(url) {
    var s = String(url || "").trim().replace(/\/+$/, "")
    var m = s.match(/^(https?):\/\/([^\/:]+)(?::(\d+))?$/)
    if (!m) return null
    return { scheme: m[1], host: m[2], port: m[3] || "" }
  }

  function serviceOrLookup() {
    if (root.service) return root.service
    // The panel may open before the widget finishes binding — resolve the
    // service directly through the shell instead of waiting.
    var candidates = []
    if (hostWidget && hostWidget.pluginId) candidates.push(hostWidget.pluginId)
    if (hostWidget && hostWidget.moduleName) candidates.push(hostWidget.moduleName)
    candidates.push("vm.9router", "jhonoryza.9router")
    var shell = root.bar && root.bar.shell ? root.bar.shell : null
    if (shell && typeof shell.serviceFor === "function") {
      for (var i = 0; i < candidates.length; i++) {
        if (!candidates[i]) continue
        var s = shell.serviceFor(candidates[i])
        if (s) {
          root.service = s
          return s
        }
      }
    }
    if (hostWidget && hostWidget.svc) {
      root.service = hostWidget.svc
      return hostWidget.svc
    }
    return null
  }

  function applyConnection() {
    var host = String(root.draftHost || "").trim()
    var portText = String(root.draftPort || "").trim()
    if (host === "" || /[\s\/:@]/.test(host)) {
      root.connectionError = "Enter a valid host (IP or hostname, no scheme or path)."
      return
    }
    if (!/^\d+$/.test(portText) || parseInt(portText, 10) < 1 || parseInt(portText, 10) > 65535) {
      root.connectionError = "Port must be a number 1-65535."
      return
    }
    var port = parseInt(portText, 10)
    var scheme = "http"
    var parsed = root.parseBaseUrl(root.baseUrl)
    if (parsed) scheme = parsed.scheme
    var baseUrl = scheme + "://" + host + ":" + port
    if (baseUrl === root.baseUrl) {
      root.connectionError = ""
      return
    }
    root.connectionError = ""
    root.connectionStatus = "Connecting to " + baseUrl + "…"
    // Persist first so the new URL survives restarts, then drive the live
    // service directly — pushSettings only re-fires when settings change.
    if (hostWidget && typeof hostWidget.persistConnection === "function") {
      hostWidget.persistConnection(host, port, baseUrl)
    }
    var svc = root.serviceOrLookup()
    if (svc && typeof svc.setConnection === "function") {
      svc.setConnection(baseUrl)
    } else if (svc) {
      svc.baseUrl = baseUrl
      root.refresh()
    } else {
      root.connectionError = "Service not ready — reopen the panel and try again."
      root.connectionStatus = ""
    }
  }

  onExpiredChanged: {
    if (root.expired && root.opened) Qt.callLater(focusPasswordIfNeeded)
    if (!root.expired) clearDraft()
  }

  onBaseUrlChanged: {
    root.connectionStatus = ""
    if (root.opened) Qt.callLater(syncConnectionDraft)
  }

  onOpenedChanged: {
    if (root.opened) {
      syncConnectionDraft()
      if (root.service && typeof root.service.refreshUsage === "function") root.service.refreshUsage(false)
      Qt.callLater(function() { if (keyCatcher) keyCatcher.forceActiveFocus() })
      Qt.callLater(focusPasswordIfNeeded)
    } else {
      clearDraft()
    }
  }

  function submitLogin() {
    if (!root.service || root.busyLogin) return
    var secret = root.draftPassword
    if (secret === "") return
    root.service.login(secret)
    // The service copies what it needs on start; drop the panel copy now so
    // the secret lives in as few places as possible.
    root.draftPassword = ""
    if (passwordField) passwordField.text = ""
  }

  function toggleRemember(value) {
    if (!root.service) return
    root.service.rememberPassword = value
    persistRemember(value)
  }

  function persistRemember(value) {
    if (!root.bar || !root.bar.shell || typeof root.bar.shell.updateEntryInline !== "function") return
    if (!hostWidget) return
    var entry = { id: hostWidget.moduleName }
    var current = hostWidget.settings || {}
    for (var k in current) if (k !== "id") entry[k] = current[k]
    entry["rememberPassword"] = value
    hostWidget.settings = entry
    root.bar.shell.updateEntryInline(hostWidget.moduleName, entry)
  }

  function openDashboard() {
    if (root.service && typeof root.service.openDashboard === "function") root.service.openDashboard()
  }

  function refresh() {
    if (root.service && typeof root.service.refresh === "function") root.service.refresh()
    if (root.service && typeof root.service.refreshUsage === "function") root.service.refreshUsage(true)
  }

  function logout() {
    if (root.service && typeof root.service.logout === "function") root.service.logout()
  }

  IpcHandler {
    target: "jhonoryza.9router.panel"

    function open(): void { root.openFromHotkey() }
    function close(): void { root.close() }
    function show(): void { root.openFromHotkey() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.barIdentity
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(400))
    contentHeight: panel.fittedContentHeight(bodyColumn.implicitHeight + Style.space(8))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: passwordField.activeFocus
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Flickable {
        anchors.fill: parent
        contentWidth: width
        contentHeight: bodyColumn.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        interactive: contentHeight > height

        Column {
          id: bodyColumn
          width: parent.width
          spacing: Style.space(12)

          PanelHero {
            width: parent.width
            title: "9Router"
            meta: root.hasActivity ? "REQUEST IN FLIGHT" : (root.expired ? "SESSION EXPIRED" : (root.authed ? "IDLE" : "CONNECTING"))
            detail: root.hasActivity
              ? String((root.activeList[0] || {}).model || "")
              : (root.service ? String(root.service.displayModel || "no requests yet") : "")
            foreground: root.bar ? root.bar.foreground : Color.foreground
            fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
          }

          // ---- live requests ------------------------------------------------
          Column {
            visible: root.hasActivity
            width: parent.width
            spacing: Style.space(6)

            PanelSectionHeader {
              width: parent.width
              text: "ACTIVE NOW"
            }

            Repeater {
              model: root.activeList

              Rectangle {
                required property var modelData
                required property int index
                width: parent.width
                height: activeRow.implicitHeight + Style.space(10)
                radius: Style.cornerRadius
                color: Style.hoverFillFor(root.bar ? root.bar.foreground : Color.foreground, Color.accent)

                Row {
                  id: activeRow
                  anchors.left: parent.left
                  anchors.right: parent.right
                  anchors.leftMargin: Style.space(12)
                  anchors.rightMargin: Style.space(12)
                  anchors.verticalCenter: parent.verticalCenter
                  spacing: Style.space(8)

                  Text {
                    textFormat: Text.PlainText
                    text: "●"
                    color: Color.accent
                    font.family: root.bar ? root.bar.fontFamily : Style.font.family
                    font.pixelSize: Style.font.body
                    anchors.verticalCenter: parent.verticalCenter

                    SequentialAnimation on opacity {
                      running: true
                      loops: Animation.Infinite
                      NumberAnimation { to: 0.3; duration: 550; easing.type: Easing.InOutQuad }
                      NumberAnimation { to: 1.0; duration: 550; easing.type: Easing.InOutQuad }
                    }
                  }

                  Column {
                    width: parent.width - Style.space(24)
                    spacing: Style.space(1)

                    Text {
                      width: parent.width
                      textFormat: Text.PlainText
                      text: String(modelData.model || "unknown model")
                      color: root.bar ? root.bar.foreground : Color.foreground
                      font.family: root.bar ? root.bar.fontFamily : Style.font.family
                      font.pixelSize: Style.font.body
                      font.bold: true
                      elide: Text.ElideRight
                    }

                    Text {
                      width: parent.width
                      textFormat: Text.PlainText
                      visible: text !== ""
                      text: {
                        var bits = []
                        if (modelData.provider) bits.push(String(modelData.provider))
                        if (modelData.account) bits.push(String(modelData.account))
                        if (modelData.count > 1) bits.push("×" + modelData.count)
                        return bits.join(" · ")
                      }
                      color: root.bar ? Qt.darker(root.bar.foreground, 1.5) : Color.muted
                      font.family: root.bar ? root.bar.fontFamily : Style.font.family
                      font.pixelSize: Style.font.caption
                      elide: Text.ElideRight
                    }
                  }
                }
              }
            }
          }

          // ---- password prompt ----------------------------------------------
          Column {
            visible: root.expired
            width: parent.width
            spacing: Style.space(8)

            PanelSectionHeader {
              width: parent.width
              text: "DASHBOARD LOGIN"
            }

            Text {
              width: parent.width
              textFormat: Text.PlainText
              wrapMode: Text.WordWrap
              text: "Session expired (restart logs the dashboard out). Type the dashboard password to sign back in."
              color: root.bar ? Qt.darker(root.bar.foreground, 1.4) : Color.muted
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.bodySmall
            }

            TextField {
              id: passwordField
              width: parent.width
              password: !root.showPassword
              enabled: !root.busyLogin
              placeholderText: "Dashboard password"
              foreground: root.bar ? root.bar.foreground : Color.foreground
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              text: root.draftPassword
              onTextChanged: if (text !== root.draftPassword) root.draftPassword = text
              onAccepted: root.submitLogin()
              Keys.onEscapePressed: root.close()
            }

            Text {
              visible: root.loginErrorText !== ""
              width: parent.width
              textFormat: Text.PlainText
              wrapMode: Text.WordWrap
              text: root.loginErrorText
              color: Color.urgent
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.bodySmall
            }

            Row {
              width: parent.width
              spacing: Style.space(8)

              Button {
                text: root.busyLogin ? "Signing in…" : "Sign in"
                selected: true
                enabled: !root.busyLogin && root.draftPassword !== ""
                foreground: root.bar ? root.bar.foreground : Color.foreground
                onClicked: root.submitLogin()
              }

              Button {
                text: root.showPassword ? "Hide" : "Show"
                enabled: !root.busyLogin
                foreground: root.bar ? root.bar.foreground : Color.foreground
                onClicked: root.showPassword = !root.showPassword
              }
            }

            Row {
              width: parent.width
              spacing: Style.space(8)

              ToggleSwitch {
                id: rememberSwitch
                anchors.verticalCenter: parent.verticalCenter
                checked: root.rememberPassword
                enabled: !root.busyLogin
                foreground: root.bar ? root.bar.foreground : Color.foreground
                onToggled: root.toggleRemember(!root.rememberPassword)
              }

              Text {
                anchors.verticalCenter: parent.verticalCenter
                textFormat: Text.PlainText
                text: "Remember password & re-login automatically"
                color: root.bar ? root.bar.foreground : Color.foreground
                font.family: root.bar ? root.bar.fontFamily : Style.font.family
                font.pixelSize: Style.font.bodySmall

                TapHandler {
                  onTapped: if (!root.busyLogin) root.toggleRemember(!root.rememberPassword)
                }
              }
            }
          }

          // ---- 30-day token usage -------------------------------------------
          Column {
            visible: root.authed || root.hasUsage || root.usageError !== ""
            width: parent.width
            spacing: Style.space(8)

            PanelSectionHeader {
              width: parent.width
              text: "TOKEN USAGE · LAST 30 DAYS"
            }

            Rectangle {
              visible: root.hasUsage
              width: parent.width
              height: totalColumn.implicitHeight + Style.space(24)
              radius: Style.cornerRadius
              color: Style.hoverFillFor(root.bar ? root.bar.foreground : Color.foreground, Color.accent)

              Column {
                id: totalColumn
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.leftMargin: Style.space(14)
                anchors.rightMargin: Style.space(14)
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(2)

                Text {
                  width: parent.width
                  textFormat: Text.PlainText
                  text: root.hasUsage ? root.formatInt(root.usage.totalTokens) : ""
                  color: root.bar ? root.bar.foreground : Color.foreground
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  font.pixelSize: Style.font.display
                  font.bold: true
                  elide: Text.ElideRight
                }

                Text {
                  width: parent.width
                  textFormat: Text.PlainText
                  text: root.hasUsage
                    ? ("total tokens · " + root.formatCompact(root.usage.totalTokens) + " · input + output")
                    : ""
                  color: root.bar ? Qt.darker(root.bar.foreground, 1.4) : Color.muted
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                }
              }
            }

            Column {
              visible: root.hasUsage
              width: parent.width
              spacing: Style.space(4)

              Repeater {
                model: root.usageRows

                Row {
                  required property var modelData
                  width: parent.width
                  spacing: Style.space(8)

                  Text {
                    width: parent.width - usageValueText.implicitWidth - Style.space(8)
                    textFormat: Text.PlainText
                    text: String(modelData.label || "")
                    color: root.bar ? Qt.darker(root.bar.foreground, 1.35) : Color.muted
                    font.family: root.bar ? root.bar.fontFamily : Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    elide: Text.ElideRight
                  }

                  Text {
                    id: usageValueText
                    anchors.verticalCenter: parent.verticalCenter
                    textFormat: Text.PlainText
                    text: String(modelData.value || "")
                    color: root.bar ? root.bar.foreground : Color.foreground
                    font.family: root.bar ? root.bar.fontFamily : Style.font.family
                    font.pixelSize: Style.font.bodySmall
                    font.bold: true
                  }
                }
              }
            }

            PanelSectionHeader {
              visible: root.usageModels.length > 0
              width: parent.width
              text: "BY MODEL · LAST 30 DAYS"
            }

            Column {
              visible: root.usageModels.length > 0
              width: parent.width
              spacing: Style.space(6)

              Repeater {
                model: root.usageModels

                Rectangle {
                  required property var modelData
                  width: parent.width
                  height: modelRow.implicitHeight + Style.space(16)
                  radius: Style.cornerRadius
                  color: Style.normalFillFor(root.bar ? root.bar.foreground : Color.foreground, Color.accent)

                  Column {
                    id: modelRow
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.leftMargin: Style.space(10)
                    anchors.rightMargin: Style.space(10)
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: Style.space(2)

                    Row {
                      width: parent.width
                      spacing: Style.space(8)

                      Text {
                        width: parent.width - modelTotalText.implicitWidth - Style.space(8)
                        textFormat: Text.PlainText
                        text: String(modelData.model || "unknown model")
                        color: root.bar ? root.bar.foreground : Color.foreground
                        font.family: root.bar ? root.bar.fontFamily : Style.font.family
                        font.pixelSize: Style.font.bodySmall
                        font.bold: true
                        elide: Text.ElideRight
                      }

                      Text {
                        id: modelTotalText
                        anchors.verticalCenter: parent.verticalCenter
                        textFormat: Text.PlainText
                        text: root.formatCompact(modelData.totalTokens)
                        color: root.bar ? root.bar.foreground : Color.foreground
                        font.family: root.bar ? root.bar.fontFamily : Style.font.family
                        font.pixelSize: Style.font.bodySmall
                        font.bold: true
                      }
                    }

                    Text {
                      width: parent.width
                      textFormat: Text.PlainText
                      text: root.modelMetaText(modelData)
                      color: root.bar ? Qt.darker(root.bar.foreground, 1.45) : Color.muted
                      font.family: root.bar ? root.bar.fontFamily : Style.font.family
                      font.pixelSize: Style.font.caption
                      elide: Text.ElideRight
                    }

                    Text {
                      width: parent.width
                      textFormat: Text.PlainText
                      text: root.modelTokenText(modelData)
                      color: root.bar ? Qt.darker(root.bar.foreground, 1.3) : Color.muted
                      font.family: root.bar ? root.bar.fontFamily : Style.font.family
                      font.pixelSize: Style.font.caption
                      elide: Text.ElideRight
                    }
                  }
                }
              }
            }

            Text {
              visible: root.hiddenModelCount > 0
              width: parent.width
              textFormat: Text.PlainText
              text: "+" + root.hiddenModelCount + " more model" + (root.hiddenModelCount === 1 ? "" : "s") + " · " + root.formatCompact(root.hiddenModelTokens) + " tokens"
              color: root.bar ? Qt.darker(root.bar.foreground, 1.45) : Color.muted
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
            }

            Text {
              visible: root.hasUsage && root.usage.requests === 0
              width: parent.width
              textFormat: Text.PlainText
              wrapMode: Text.WordWrap
              text: "No requests recorded in the last 30 days."
              color: root.bar ? Qt.darker(root.bar.foreground, 1.4) : Color.muted
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.bodySmall
              font.italic: true
            }

            Text {
              visible: root.hasUsage && root.usageFetchText !== ""
              width: parent.width
              textFormat: Text.PlainText
              text: "30-day stats updated " + root.usageFetchText
              color: root.bar ? Qt.darker(root.bar.foreground, 1.6) : Color.muted
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.caption
            }

            Text {
              visible: !root.hasUsage && root.authed && root.usageLoading
              width: parent.width
              textFormat: Text.PlainText
              wrapMode: Text.WordWrap
              text: "Loading 30-day token usage…"
              color: root.bar ? Qt.darker(root.bar.foreground, 1.4) : Color.muted
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.bodySmall
              font.italic: true
            }

            Text {
              visible: root.usageError !== ""
              width: parent.width
              textFormat: Text.PlainText
              wrapMode: Text.WordWrap
              text: "Usage: " + root.usageError
              color: Color.urgent
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.bodySmall
            }

            Text {
              visible: !root.hasUsage && root.authed && !root.usageLoading && root.usageError === ""
              width: parent.width
              textFormat: Text.PlainText
              wrapMode: Text.WordWrap
              text: "Waiting for 30-day usage stats…"
              color: root.bar ? Qt.darker(root.bar.foreground, 1.4) : Color.muted
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.bodySmall
              font.italic: true
            }
          }

          Text {
            visible: !root.expired && root.serviceError !== ""
            width: parent.width
            textFormat: Text.PlainText
            wrapMode: Text.WordWrap
            text: "Dashboard: " + root.serviceError
            color: root.bar ? Qt.darker(root.bar.foreground, 1.4) : Color.muted
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.bodySmall
            font.italic: true
          }

          // ---- connection -------------------------------------------------------
          Column {
            width: parent.width
            spacing: Style.space(8)

            PanelSectionHeader {
              width: parent.width
              text: "CONNECTION"
            }

            Row {
              width: parent.width
              spacing: Style.space(8)

              Column {
                width: (parent.width - Style.space(8)) * 0.62
                spacing: Style.space(4)

                Text {
                  textFormat: Text.PlainText
                  text: "Host"
                  color: root.bar ? Qt.darker(root.bar.foreground, 1.4) : Color.muted
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  font.pixelSize: Style.font.caption
                }

                TextField {
                  id: hostField
                  width: parent.width
                  placeholderText: "localhost"
                  foreground: root.bar ? root.bar.foreground : Color.foreground
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  text: root.draftHost
                  onTextChanged: if (text !== root.draftHost) root.draftHost = text
                  onAccepted: root.applyConnection()
                  Keys.onEscapePressed: root.close()
                }
              }

              Column {
                width: (parent.width - Style.space(8)) * 0.38
                spacing: Style.space(4)

                Text {
                  textFormat: Text.PlainText
                  text: "Port"
                  color: root.bar ? Qt.darker(root.bar.foreground, 1.4) : Color.muted
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  font.pixelSize: Style.font.caption
                }

                TextField {
                  id: portField
                  width: parent.width
                  placeholderText: "20128"
                  inputMethodHints: Qt.ImhDigitsOnly
                  foreground: root.bar ? root.bar.foreground : Color.foreground
                  font.family: root.bar ? root.bar.fontFamily : Style.font.family
                  text: root.draftPort
                  onTextChanged: if (text !== root.draftPort) root.draftPort = text
                  onAccepted: root.applyConnection()
                  Keys.onEscapePressed: root.close()
                }
              }
            }

            Text {
              visible: root.connectionError !== ""
              width: parent.width
              textFormat: Text.PlainText
              wrapMode: Text.WordWrap
              text: root.connectionError
              color: Color.urgent
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.bodySmall
            }

            Text {
              visible: root.connectionStatus !== "" && root.connectionError === ""
              width: parent.width
              textFormat: Text.PlainText
              wrapMode: Text.WordWrap
              text: root.connectionStatus
              color: root.bar ? Qt.darker(root.bar.foreground, 1.4) : Color.muted
              font.family: root.bar ? root.bar.fontFamily : Style.font.family
              font.pixelSize: Style.font.bodySmall
              font.italic: true
            }

            Button {
              text: "Apply & reconnect"
              foreground: root.bar ? root.bar.foreground : Color.foreground
              enabled: root.draftHost.trim() !== "" && root.draftPort.trim() !== ""
              onClicked: root.applyConnection()
            }
          }

          // ---- footer actions ---------------------------------------------------
          Row {
            width: parent.width
            spacing: Style.space(8)

            Button {
              text: "Open dashboard"
              foreground: root.bar ? root.bar.foreground : Color.foreground
              onClicked: root.openDashboard()
            }

            Button {
              text: "Refresh"
              foreground: root.bar ? root.bar.foreground : Color.foreground
              onClicked: root.refresh()
            }

            Button {
              visible: root.authed || root.expired
              text: "Log out"
              foreground: root.bar ? root.bar.foreground : Color.foreground
              onClicked: root.logout()
            }
          }

          Text {
            visible: root.lastFetchText !== ""
            width: parent.width
            textFormat: Text.PlainText
            text: "Live updated " + root.lastFetchText + (root.baseUrl !== "" ? " · " + root.baseUrl : "")
            color: root.bar ? Qt.darker(root.bar.foreground, 1.6) : Color.muted
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Style.font.caption
          }
        }
      }
    }
  }
}
