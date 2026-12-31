import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "ChatAdapters.js" as Adapters
import "Stream.js" as Stream

// A fullscreen, keyboard-exclusive chat surface for the machine's default
// coding agent. The agent is driven over a persistent JSON protocol (one
// command per line on stdin, one event per line on stdout); the per-agent wire
// formats live in ChatAdapters.js. The overlay is loaded only while it is
// summoned, so Esc tears the agent process down with it.
Item {
  id: root

  // Injected by omarchy-shell before open() is called.
  property string omarchyPath: Quickshell.env("OMARCHY_PATH")
  property var shell: null
  property var manifest: null

  readonly property string home: Quickshell.env("HOME") || "/home"
  readonly property string ipcId: (manifest && manifest.id) || "robson.agent-chat"
  readonly property string agentFile: (Quickshell.env("XDG_CONFIG_HOME") || home + "/.config") + "/omarchy/defaults/agent"

  // ------------------------------------------------------------- state

  property bool opened: false
  property bool streaming: false
  property bool agentReady: false
  property string inputText: ""
  property string statusText: ""
  property string modelName: ""
  property bool agentResolved: false
  property string defaultAgent: ""
  property var adapter: null
  property bool unsupportedNotified: false
  property bool selfKilled: false
  // The agent ended while the chat is open. The next message starts another.
  property bool stopped: false

  // Index of the assistant bubble currently receiving deltas, or -1 when the
  // next delta should open a fresh bubble. Reset on every message_start so a
  // tool-using turn grows a new bubble instead of appending to the old one.
  property int currentIndex: -1
  property bool stickToBottom: true
  // Streamed text is buffered and written to the model at most every
  // flushTimer.interval ms. pi emits one text_delta per ~1.3 characters, so
  // writing each one straight through means a model write, a re-layout, and a
  // full markdown re-parse per character.
  property string pendingText: ""

  // Memory exhaustion boundaries. One protocol record can be large and still be
  // fine: pi repeats a run's whole message list in `agent_end`, and omp lists
  // its commands on start. Past the ceiling a record is skipped, and the
  // conversation goes on (`agent_settled` is what settles a run).
  readonly property int maxRecordBytes: 8388608      // 8 MiB per stdout record
  readonly property int maxFrameBytes: 65536         // 64 KiB per stderr line
  readonly property int maxMessageBytes: 32768       // 32 KiB per message text
  readonly property int maxAssistantBytes: 131072    // 128 KiB per assistant reply turn
  readonly property int maxMessageCount: 100         // at most 100 messages retained in model
  readonly property int maxTotalModelBytes: 524288   // 512 KiB total text retained across model

  property int totalModelBytes: 0
  // Set for each process, so that nothing left of one reaches the next.
  property var readStdout: null
  property var readStderr: null

  // Text to send once the agent has started.
  property string waitingPrompt: ""

  // Optimistic until the one-line agent file has been read, so the composer
  // does not flicker to "unsupported" for the first frame of every open.
  readonly property bool rpcSupported: !root.agentResolved || (!!root.adapter && root.adapter.supported)

  readonly property string statusLabel: {
    if (root.agentResolved && !root.rpcSupported) return strings.t("status.unavailable")
    if (root.stopped) return strings.t("status.stopped")
    if (!root.agentReady) return strings.t("status.connecting")
    if (root.streaming) return root.statusText || strings.t("status.thinking")
    return root.modelName || strings.t("status.ready")
  }

  // ------------------------------------------------------------- theme

  property color background: Commons.Color.menu.background
  property color foreground: Commons.Color.menu.text
  property color border: Commons.Color.menu.border
  property color scrim: Commons.Color.menu.scrim
  property color accent: Commons.Color.menu.selectedBackground
  property color accentText: Commons.Color.menu.selectedText
  property color danger: Commons.Color.urgent
  property var borderSpec: Border.surfaceSpec("menu", "border", border, Math.max(1, Style.space(2)))
  property var inputBorderSpec: Border.surfaceSpec("menu", "border", Util.alpha(foreground, 0.2), 1)
  readonly property int cornerRadius: Style.cornerRadius
  property string fontFamily: Style.font.menuFamily
  // The shell draws text natively, which is sharpest on whole pixels but doubles
  // or drops columns off them. At a scale such as 1.25 most positions are off.
  readonly property real pixelRatio: panel.devicePixelRatio || 1
  readonly property int textRendering: pixelRatio % 1 === 0 ? Text.NativeRendering : Text.QtRendering
  function onPixel(position) { return Math.round(position * pixelRatio) / pixelRatio }
  property int contentMargin: Style.spacing.panelPadding
  property int headerHeight: Math.max(Style.space(34), Style.font.title + Style.spacing.controlPaddingY * 2)
  property int inputHeight: Style.space(42)
  readonly property int cardWidth: Math.min(Style.space(780), panel.width - Style.gapsOut * 2)
  readonly property int cardHeight: Math.min(Style.space(640), panel.height - Style.gapsOut * 2)

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }

  // ------------------------------------------------------- lifecycle API

  function open(payloadJson) {
    // Summoned again while open: the conversation goes on.
    if (root.opened) {
      Qt.callLater(function() { inputField.forceActiveFocus() })
      return "ok"
    }
    var payload = ({})
    try { payload = JSON.parse(payloadJson || "{}") } catch (e) { payload = ({}) }
    if (payload.fontFamily) root.fontFamily = payload.fontFamily

    root.opened = true
    root.streaming = false
    root.agentReady = false
    root.inputText = ""
    root.statusText = ""
    root.modelName = ""
    root.currentIndex = -1
    root.stickToBottom = true
    root.unsupportedNotified = false
    root.selfKilled = false
    root.stopped = false
    root.waitingPrompt = ""
    root.pendingText = ""
    root.totalModelBytes = 0
    flushTimer.stop()
    killTimer.stop()
    messageModel.clear()
    inputField.text = ""

    root.maybeStart()

    Qt.callLater(function() { inputField.forceActiveFocus() })
    return "ok"
  }

  // Called by the shell both when the user closes us and when hide() is
  // invoked from outside. Killing the process is the whole teardown: the
  // Loader drops this item next, taking the Process with it.
  function close() {
    root.opened = false
    root.streaming = false
    root.agentReady = false
    root.pendingText = ""
    flushTimer.stop()
    killTimer.stop()
    root.currentIndex = -1
    root.stickToBottom = true
    if (agentProc.running) {
      agentProc.signal(15)
      killTimer.restart()
    }
  }

  function toggle() {
    if (root.opened) root.dismiss()
    else root.open("{}")
  }

  // Esc path: close locally, then ask the host to forget the open state so
  // `omarchy-shell shell toggle` is a summon again.
  function dismiss() {
    root.close()
    if (root.shell && typeof root.shell.hide === "function")
      root.shell.hide(root.ipcId)
  }

  function applyAgentResolution(name) {
    root.defaultAgent = name
    root.agentResolved = true
    // Never swap the protocol out from under a running conversation.
    if (!agentProc.running) root.adapter = Adapters.adapterFor(name)
    root.maybeStart()
  }

  function maybeStart() {
    if (!root.opened || agentProc.running) return
    if (!root.agentResolved) return
    if (!root.rpcSupported) {
      if (!root.unsupportedNotified) {
        root.unsupportedNotified = true
        root.addMessage("error", strings.t("unsupported." + root.adapter.reason).arg(root.defaultAgent))
      }
      return
    }
    root.startAgent()
  }

  function startAgent() {
    if (agentProc.running) return
    if (!root.adapter || !root.adapter.supported) return
    root.readStdout = Stream.lineReader(root.maxRecordBytes, root.handleEvent, function() {
      root.addMessage("system", strings.t("skippedRecord").arg(Commons.I18n.formatNumber(root.maxRecordBytes / 1048576)))
    })
    root.readStderr = Stream.lineReader(root.maxFrameBytes, function(line) {
      if (line.trim()) root.addMessage("system", line.trim())
    }, null)
    root.stopped = false
    agentProc.command = root.adapter.command()
    agentProc.running = true
  }

  // --------------------------------------------------------- agent protocol

  function send(command) {
    if (!agentProc.running) return
    agentProc.write(JSON.stringify(command) + "\n")
  }

  function sendPrompt() {
    if (!root.rpcSupported || !root.adapter) return
    var text = root.inputText.trim()
    if (!text) return
    if (root.stopped && !agentProc.running) {
      root.waitingPrompt = text
      root.startAgent()
      return
    }
    if (!root.agentReady) return

    var command = root.adapter.prompt(text, root.streaming)
    if (!command) return

    root.addMessage("user", text)
    inputField.text = ""
    root.inputText = ""
    root.stickToBottom = true

    if (!root.streaming) {
      root.streaming = true
      root.statusText = ""
    }
    root.send(command)
  }

  // Aborts the in-flight turn. Uses the adapter's abort command when one
  // exists; otherwise terminates the agent process for this turn.
  function abortTurn() {
    if (!root.streaming || !agentProc.running) return
    var cancel = root.adapter && root.adapter.abort ? root.adapter.abort() : null
    if (cancel) {
      root.send(cancel)
    } else {
      root.selfKilled = true
      root.addMessage("system", strings.t("noAbort"))
      agentProc.signal(15)
      killTimer.restart()
    }
  }

  // The adapter turns a raw stdout line into normalized events; this file only
  // knows how to render them.
  function handleEvent(line) {
    if (!root.adapter) return
    var events = root.adapter.translate(line)
    for (var i = 0; i < events.length; i++) root.applyEvent(events[i])
  }

  function applyEvent(event) {
    switch (event.kind) {
    case "stream_start":
      root.streaming = true
      break
    case "assistant_reset":
      root.flushText()
      root.currentIndex = -1
      break
    case "text":
      root.appendText(event.delta)
      break
    case "assistant_end":
      root.flushText()
      root.onAssistantEnd(event.text)
      break
    case "tool":
      root.flushText()
      root.addMessage("tool", event.name || "tool", event.detail || "")
      break
    case "status":
      root.statusText = event.key ? strings.t(event.key).arg(event.args[0]).arg(event.args[1]) : event.text || ""
      break
    case "model":
      root.modelName = event.name || ""
      break
    case "settled":
      root.flushText()
      root.finalizeAssistant()
      root.streaming = false
      root.currentIndex = -1
      root.statusText = ""
      break
    case "error":
      root.flushText()
      root.streaming = false
      root.addMessage("error", event.key ? strings.t(event.key) : event.text || strings.t("rejected"))
      break
    case "system":
      root.flushText()
      root.addMessage("system", event.key ? strings.t(event.key).arg(event.arg || "") : event.text || "")
      break
    case "dialog":
      // A blocking dialog would hang the agent: answer it as cancelled.
      var cancel = root.adapter && root.adapter.cancelDialog ? root.adapter.cancelDialog(event.id) : null
      if (cancel) root.send(cancel)
      break
    }
  }

  function onAssistantEnd(text) {
    if (root.currentIndex >= 0) {
      var current = messageModel.get(root.currentIndex)
      if (text && current && !current.msgText) {
        var whole = text.slice(0, root.maxAssistantBytes)
        root.totalModelBytes += whole.length
        messageModel.setProperty(root.currentIndex, "msgText", whole)
      }
      messageModel.setProperty(root.currentIndex, "msgMarkdown", true)
    } else if (text) {
      root.addMessage("assistant", text, "", true)
    }
  }

  // ------------------------------------------------------- message store

  ListModel { id: messageModel }

  // Coalesces streamed deltas into one model write per interval.
  Timer {
    id: flushTimer
    interval: 50
    repeat: false
    onTriggered: root.flushText()
  }

  function pruneModel(incomingBytes) {
    var extra = incomingBytes || 0
    while (messageModel.count > 0 && (messageModel.count >= root.maxMessageCount || (root.totalModelBytes + extra) > root.maxTotalModelBytes)) {
      var first = messageModel.get(0)
      var len = ((first && first.msgText) ? first.msgText.length : 0) + ((first && first.msgDetail) ? first.msgDetail.length : 0)
      root.totalModelBytes = Math.max(0, root.totalModelBytes - len)
      messageModel.remove(0)
      if (root.currentIndex > 0) root.currentIndex--
      else if (root.currentIndex === 0) root.currentIndex = -1
    }
  }

  function addMessage(kind, text, detail, markdown) {
    var safeText = String(text || "").slice(0, kind === "assistant" ? root.maxAssistantBytes : root.maxMessageBytes)
    var safeDetail = String(detail || "").slice(0, root.maxMessageBytes)
    var msgLen = safeText.length + safeDetail.length
    root.pruneModel(msgLen)
    messageModel.append({
      msgKind: kind,
      msgText: safeText,
      msgDetail: safeDetail,
      msgMarkdown: markdown === true
    })
    root.totalModelBytes += msgLen
    if (kind === "assistant") root.currentIndex = messageModel.count - 1
  }

  function appendText(delta) {
    if (!delta) return
    if (root.pendingText.length >= root.maxAssistantBytes) return
    var allowed = root.maxAssistantBytes - root.pendingText.length
    root.pendingText += delta.slice(0, allowed)
    if (!flushTimer.running) flushTimer.start()
  }

  function flushText() {
    flushTimer.stop()
    if (!root.pendingText) return
    var delta = root.pendingText
    root.pendingText = ""
    if (root.currentIndex < 0 || root.currentIndex >= messageModel.count) {
      root.addMessage("assistant", "", "", false)
    }
    var current = messageModel.get(root.currentIndex).msgText || ""
    if (current.length >= root.maxAssistantBytes) return

    var toAdd = delta.slice(0, root.maxAssistantBytes - current.length)
    var updated = current + toAdd
    if (current.length + delta.length > root.maxAssistantBytes) {
      updated += "\n\n" + strings.t("truncated")
    }
    var addedBytes = updated.length - current.length
    root.pruneModel(addedBytes)
    root.totalModelBytes += addedBytes
    messageModel.setProperty(root.currentIndex, "msgText", updated)
  }

  // The turn is done: switch the finished bubble to Markdown. While it is
  // streaming it stays plain text so Qt does not re-parse the document on
  // every flush.
  function finalizeAssistant() {
    if (root.currentIndex >= 0 && root.currentIndex < messageModel.count)
      messageModel.setProperty(root.currentIndex, "msgMarkdown", true)
  }

  Timer {
    id: killTimer
    interval: 2000
    repeat: false
    onTriggered: {
      if (agentProc.running) agentProc.signal(9)
    }
  }

  Component.onDestruction: {
    if (agentProc.running) agentProc.signal(15)
  }

  // ------------------------------------------------------- agent wiring

  Process {
    id: agentProc
    running: false
    stdinEnabled: true
    workingDirectory: root.home

    stdout: SplitParser {
      splitMarker: ""
      onRead: function(chunk) { if (root.readStdout) root.readStdout(chunk) }
    }

    stderr: SplitParser {
      splitMarker: ""
      onRead: function(chunk) { if (root.readStderr) root.readStderr(chunk) }
    }

    onStarted: {
      root.agentReady = true
      var commands = root.adapter ? root.adapter.startCommands() : []
      for (var i = 0; i < commands.length; i++) root.send(commands[i])
      if (root.waitingPrompt) {
        root.waitingPrompt = ""
        root.sendPrompt()
      }
    }

    onExited: function(exitCode, exitStatus) {
      killTimer.stop()
      root.flushText()
      root.finalizeAssistant()
      root.currentIndex = -1
      root.agentReady = false
      root.streaming = false
      root.statusText = ""
      root.stopped = root.opened
      root.waitingPrompt = ""
      if (root.opened && !root.selfKilled) {
        // 127 is the shell's "command not found".
        root.addMessage("error", exitCode === 127 ? strings.t("notInstalled").arg(root.defaultAgent)
          : strings.t("exited").arg(exitCode))
      }
      if (root.opened) root.addMessage("system", strings.t("restartHint"))
      root.selfKilled = false
    }
  }

  // The default agent lives in a one-line file written by `omarchy default
  // agent`; the adapter registry decides how (or whether) the modal can talk
  // to it.
  FileView {
    path: root.agentFile
    watchChanges: true
    printErrors: false
    onLoaded: root.applyAgentResolution(String(text() || "").trim().split("\n")[0].trim() || "pi")
    onLoadFailed: root.applyAgentResolution("pi")
    onFileChanged: reload()
  }

  // ------------------------------------------------------------- surface

  PanelWindow {
    id: panel
    visible: root.opened
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    WlrLayershell.namespace: "omarchy-agent-chat"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive
    exclusionMode: ExclusionMode.Ignore

    // Esc and Ctrl+Enter must be handled inside this window: the plugin root
    // Item is hosted outside any window surface, so key handlers attached
    // there never fire. Key events only reach items inside the mapped
    // layer-shell surface, and they propagate up from the focused item's
    // ancestors. The card is the common ancestor of every focusable control
    // (the composer input and the selectable replies), so it catches Esc and
    // Ctrl+Enter without stealing focus from the composer.

    Rectangle {
      anchors.fill: parent
      color: root.scrim
    }

    MouseArea {
      anchors.fill: parent
      onClicked: root.dismiss()
    }

    BorderSurface {
      id: card
      width: root.cardWidth
      height: root.cardHeight
      x: root.onPixel((parent.width - width) / 2)
      y: root.onPixel((parent.height - height) / 2)
      radius: root.cornerRadius
      color: root.background
      borderSpec: root.borderSpec
      padding: root.contentMargin

      Keys.priority: Keys.BeforeItem
      Keys.onPressed: function(event) {
        if (event.key === Qt.Key_Escape && root.opened) {
          root.dismiss()
          event.accepted = true
          return
        }
        if ((event.key === Qt.Key_Return || event.key === Qt.Key_Enter)
            && (event.modifiers & Qt.ControlModifier)
            && root.streaming) {
          root.abortTurn()
          event.accepted = true
        }
      }

      // Swallow clicks on the card so the dismissing scrim MouseArea under it
      // never fires. Clicking the card also returns focus to the composer.
      MouseArea {
        anchors.fill: parent
        onClicked: inputField.forceActiveFocus()
      }

      ColumnLayout {
        anchors.fill: parent
        anchors.topMargin: card.contentTopInset
        anchors.rightMargin: card.contentRightInset
        anchors.bottomMargin: card.contentBottomInset
        anchors.leftMargin: card.contentLeftInset
        spacing: Style.spacing.sm

        // ---------------------------------------------------------- header
        RowLayout {
          Layout.fillWidth: true
          Layout.preferredHeight: root.headerHeight
          spacing: Style.space(10)

          Text {
            text: "󰚩"
            textFormat: Text.PlainText
            color: root.accentText
            font.family: root.fontFamily
            renderType: root.textRendering
            font.pixelSize: Style.font.heading
            Layout.alignment: Qt.AlignVCenter
          }

          Text {
            text: strings.t("title")
            textFormat: Text.PlainText
            color: root.foreground
            font.family: root.fontFamily
            renderType: root.textRendering
            font.pixelSize: Style.font.heading
            font.bold: true
            Layout.alignment: Qt.AlignVCenter
          }

          Text {
            text: root.defaultAgent ? "· " + root.defaultAgent : ""
            textFormat: Text.PlainText
            color: root.foreground
            opacity: 0.55
            font.family: root.fontFamily
            renderType: root.textRendering
            font.pixelSize: Style.font.caption
            Layout.alignment: Qt.AlignVCenter
          }

          Item { Layout.fillWidth: true }

          Rectangle {
            Layout.preferredHeight: Style.space(22)
            Layout.preferredWidth: statusLabelText.implicitWidth + Style.space(18)
            Layout.alignment: Qt.AlignVCenter
            radius: Style.space(11)
            color: root.streaming ? Util.alpha(root.accentText, 0.22) : Util.alpha(root.foreground, 0.1)

            Text {
              id: statusLabelText
              anchors.centerIn: parent
              text: root.statusLabel
              textFormat: Text.PlainText
              color: root.streaming ? root.accentText : root.foreground
              font.family: root.fontFamily
              renderType: root.textRendering
              font.pixelSize: Style.font.caption
              font.bold: true
            }
          }
        }

        Rectangle {
          Layout.fillWidth: true
          Layout.preferredHeight: Style.spacing.hairline
          color: Util.alpha(root.foreground, 0.15)
        }

        // ------------------------------------------------------------ chat
        ListView {
          id: chatList
          Layout.fillWidth: true
          Layout.fillHeight: true
          clip: true
          model: messageModel
          spacing: Style.space(12)
          boundsBehavior: Flickable.StopAtBounds

          onMovementEnded: root.stickToBottom = chatList.atYEnd
          onContentHeightChanged: if (root.stickToBottom) chatList.positionViewAtEnd()

          delegate: Item {
            id: messageRow
            required property int index
            required property string msgKind
            required property string msgText
            required property string msgDetail
            required property bool msgMarkdown

            readonly property bool isUser: msgKind === "user"
            readonly property bool isAssistant: msgKind === "assistant"
            readonly property bool isTool: msgKind === "tool"
            readonly property bool isError: msgKind === "error"

            width: chatList.width
            height: contentColumn.implicitHeight

            Column {
              id: contentColumn
              width: parent.width
              spacing: 0

              // User bubble, right-aligned.
              BorderSurface {
                visible: messageRow.isUser
                x: parent.width - width
                width: Math.min(parent.width * 0.9,
                                Math.max(Style.space(120), userText.implicitWidth + Style.space(26)))
                height: userText.implicitHeight + Style.space(18)
                radius: root.cornerRadius
                color: root.accent
                borderSpec: Border.none()

                Text {
                  id: userText
                  anchors.fill: parent
                  anchors.margins: Style.space(9)
                  text: messageRow.msgText
                  textFormat: Text.PlainText
                  color: root.accentText
                  font.family: root.fontFamily
                  renderType: root.textRendering
                  font.pixelSize: Style.font.body
                  font.bold: true
                  wrapMode: Text.Wrap
                }
              }

              // Assistant reply, markdown-rendered and selectable.
              TextEdit {
                visible: messageRow.isAssistant
                width: parent.width
                readOnly: true
                selectByMouse: true
                wrapMode: TextEdit.Wrap
                textFormat: messageRow.msgMarkdown ? TextEdit.MarkdownText : TextEdit.PlainText
                text: messageRow.msgText.length > 0
                  ? (messageRow.msgMarkdown ? Stream.inertMarkdown(messageRow.msgText) : messageRow.msgText)
                  : (messageRow.index === root.currentIndex && root.streaming ? "…" : "")
                color: root.foreground
                font.family: root.fontFamily
                renderType: root.textRendering
                font.pixelSize: Style.font.body
                selectionColor: root.accent
                selectedTextColor: root.accentText
                Keys.onPressed: function(event) {
                  if (!event.matches(StandardKey.Copy) || !selectedText) return
                  Quickshell.clipboardText = Stream.plain(selectedText)
                  event.accepted = true
                }
              }

              // Tool / system / error line. Rendered as plain text: the agent
              // controls this string, and AutoText would let it inject markup.
              Text {
                visible: !messageRow.isUser && !messageRow.isAssistant
                width: parent.width
                text: (messageRow.isTool ? "⚙ " : (messageRow.isError ? "✕ " : "• "))
                  + messageRow.msgText
                  + (messageRow.msgDetail ? "   " + messageRow.msgDetail : "")
                textFormat: Text.PlainText
                color: messageRow.isError ? root.danger : root.foreground
                opacity: messageRow.isTool ? 0.6 : 0.8
                font.family: root.fontFamily
                renderType: root.textRendering
                font.pixelSize: Style.font.bodySmall
                wrapMode: Text.Wrap
              }
            }
          }

          // Empty state.
          Column {
            anchors.centerIn: parent
            width: parent.width
            spacing: Style.space(8)
            visible: messageModel.count === 0

            Text {
              width: parent.width
              text: "󰚩"
              textFormat: Text.PlainText
              color: root.accentText
              opacity: 0.75
              font.family: root.fontFamily
              renderType: root.textRendering
              font.pixelSize: Style.font.displayLarge
              horizontalAlignment: Text.AlignHCenter
            }

            Text {
              width: parent.width
              text: root.rpcSupported
                ? strings.t("empty")
                : strings.t("empty.unsupported")
              textFormat: Text.PlainText
              color: root.foreground
              opacity: 0.6
              font.family: root.fontFamily
              renderType: root.textRendering
              font.pixelSize: Style.font.body
              horizontalAlignment: Text.AlignHCenter
              wrapMode: Text.Wrap
            }
          }
        }

        // -------------------------------------------------------- composer
        BorderSurface {
          Layout.fillWidth: true
          Layout.preferredHeight: root.inputHeight
          radius: root.cornerRadius
          color: Util.alpha(root.foreground, 0.06)
          borderSpec: root.inputBorderSpec

          TextInput {
            id: inputField
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            anchors.leftMargin: Style.space(12)
            anchors.rightMargin: Style.space(12)
            enabled: root.rpcSupported
            clip: true
            maximumLength: 8192
            color: root.foreground
            font.family: root.fontFamily
            renderType: root.textRendering
            font.pixelSize: Style.font.body
            selectionColor: root.accent
            selectedTextColor: root.accentText
            selectByMouse: true

            onTextChanged: root.inputText = text

            Keys.onPressed: function(event) {
              if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
                root.sendPrompt()
                event.accepted = true
              }
            }
          }

          Text {
            anchors.left: inputField.left
            anchors.right: inputField.right
            anchors.verticalCenter: parent.verticalCenter
            visible: !inputField.text.length
            text: root.rpcSupported
              ? (root.streaming ? strings.t("input.steer") : strings.t("input.ask"))
              : strings.t("input.unsupported")
            textFormat: Text.PlainText
            color: root.foreground
            opacity: 0.42
            elide: Text.ElideRight
            font.family: root.fontFamily
            renderType: root.textRendering
            font.pixelSize: Style.font.body
          }
        }

        // ----------------------------------------------------------- hints
        RowLayout {
          Layout.fillWidth: true
          Layout.preferredHeight: Style.space(20)
          spacing: Style.space(16)

          RowLayout {
            spacing: Style.space(6)

            Rectangle {
              Layout.preferredHeight: Style.space(18)
              Layout.preferredWidth: enterKey.implicitWidth + Style.space(10)
              Layout.alignment: Qt.AlignVCenter
              radius: Style.space(4)
              color: Util.alpha(root.foreground, 0.1)

              Text {
                id: enterKey
                anchors.centerIn: parent
                text: "Enter"
                textFormat: Text.PlainText
                color: root.foreground
                font.family: root.fontFamily
                renderType: root.textRendering
                font.pixelSize: Style.font.caption
              }
            }

            Text {
              text: root.streaming ? strings.t("hint.steer") : strings.t("hint.send")
              textFormat: Text.PlainText
              color: root.foreground
              opacity: 0.6
              font.family: root.fontFamily
              renderType: root.textRendering
              font.pixelSize: Style.font.caption
              Layout.alignment: Qt.AlignVCenter
            }
          }

          RowLayout {
            visible: root.streaming
            spacing: Style.space(6)

            Rectangle {
              Layout.preferredHeight: Style.space(18)
              Layout.preferredWidth: abortKey.implicitWidth + Style.space(10)
              Layout.alignment: Qt.AlignVCenter
              radius: Style.space(4)
              color: Util.alpha(root.foreground, 0.1)

              Text {
                id: abortKey
                anchors.centerIn: parent
                text: "Ctrl+Enter"
                textFormat: Text.PlainText
                color: root.foreground
                font.family: root.fontFamily
                renderType: root.textRendering
                font.pixelSize: Style.font.caption
              }
            }

            Text {
              text: strings.t("hint.abort")
              textFormat: Text.PlainText
              color: root.foreground
              opacity: 0.6
              font.family: root.fontFamily
              renderType: root.textRendering
              font.pixelSize: Style.font.caption
              Layout.alignment: Qt.AlignVCenter
            }
          }

          RowLayout {
            spacing: Style.space(6)

            Rectangle {
              Layout.preferredHeight: Style.space(18)
              Layout.preferredWidth: escKey.implicitWidth + Style.space(10)
              Layout.alignment: Qt.AlignVCenter
              radius: Style.space(4)
              color: Util.alpha(root.foreground, 0.1)

              Text {
                id: escKey
                anchors.centerIn: parent
                text: "Esc"
                textFormat: Text.PlainText
                color: root.foreground
                font.family: root.fontFamily
                renderType: root.textRendering
                font.pixelSize: Style.font.caption
              }
            }

            Text {
              text: strings.t("hint.end")
              textFormat: Text.PlainText
              color: root.foreground
              opacity: 0.6
              font.family: root.fontFamily
              renderType: root.textRendering
              font.pixelSize: Style.font.caption
              Layout.alignment: Qt.AlignVCenter
            }
          }

          Item { Layout.fillWidth: true }
        }
      }
    }
  }
}
