import QtQuick
import Quickshell

// Started by load.sh. Each step waits for its condition, then acts.
ShellRoot {
  id: test

  property var chat: null
  property int hidden: 0
  property bool failed: false
  property int step: 0
  property int waited: 0

  function check(ok, name) {
    if (!ok) { failed = true; console.log("FAIL " + name) }
  }

  function finish() {
    timer.stop()
    if (!failed) console.log("RESULT ok")
    Qt.quit()
  }

  function find(item, wanted) {
    if (wanted(item)) return item
    for (var i = 0; i < item.children.length; i++) {
      var found = find(item.children[i], wanted)
      if (found) return found
    }
    return null
  }

  function content() {
    for (var i = 0; i < chat.data.length; i++) if (chat.data[i].contentItem) return chat.data[i].contentItem
    return null
  }

  function messages() {
    var list = find(content(), function(i) { return i.model && i.positionViewAtEnd })
    var out = []
    for (var i = 0; i < list.model.count; i++) out.push(list.model.get(i))
    return out
  }

  function kinds() { return messages().map(function(m) { return m.msgKind }).join(" ") }

  function say(text) { chat.inputText = text; chat.sendPrompt() }

  readonly property var steps: [
    { name: "connects past a 100 KB record", until: function() { return chat.agentReady && chat.modelName === "Test model" },
      then: function() { say("hello") } },
    { name: "gets a reply", until: function() { return !chat.streaming && messages().length > 3 },
      then: function() {
        check(kinds() === "user tool system assistant", "keeps going past a 9 MB record and a long stderr line: " + kinds())
        check(messages()[3].msgText.indexOf("**Done.**") === 0, "has the whole reply")
        chat.open("{}")
        check(messages().length === 4 && chat.agentReady, "keeps the conversation when summoned again")
      } },
    { name: "lays the reply out", until: function() { return test.waited > 8 },
      then: function() {
        if (Quickshell.env("PICTURE")) content().children[0].parent.children[content().children.length - 1].grabToImage(function(r) { r.saveToFile(Quickshell.env("PICTURE")) })
      } },
    { name: "waits for the picture", until: function() { return test.waited > 5 }, then: function() { say("quit") } },
    { name: "notices the agent stopping", until: function() { return chat.stopped },
      then: function() { check(!chat.streaming, "unlocks"); say("again") } },
    { name: "starts it again with the next message", until: function() { return chat.agentReady && !chat.streaming && kinds().slice(-9) === "assistant" },
      then: function() { chat.dismiss(); check(hidden === 1 && !chat.opened, "closes and tells the shell") } }
  ]

  Component.onCompleted: {
    var component = Qt.createComponent("file://" + Quickshell.env("PLUGIN") + "/Chat.qml")
    if (component.status !== Component.Ready) {
      check(false, component.errorString())
      Qt.callLater(finish)
      return
    }
    chat = component.createObject(test, { shell: { hide: function() { test.hidden++ } } })
    chat.open("{}")
    timer.start()
  }

  Timer {
    id: timer
    interval: 50
    repeat: true
    onTriggered: {
      var now = test.steps[test.step]
      test.waited++
      if (now.until()) {
        now.then()
        test.waited = 0
        if (++test.step === test.steps.length) test.finish()
      } else if (test.waited > 80) {
        test.check(false, now.name)
        test.finish()
      }
    }
  }
}
