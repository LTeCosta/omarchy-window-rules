import QtQuick
import Quickshell
import Quickshell.Io
import "Model.js" as Model
import "Shared.js" as Shared

// Driver for store.smoke.sh's panel run: one Panel without a bar, on its own
// state directory, a fake hyprctl and omarchy-shell first on PATH. Prints
// "SMOKE ok - ..." or "SMOKE not ok - ..." per assertion and
// "SMOKE done <failures>" at the end.
ShellRoot {
  id: root

  readonly property string stateDir: Model.stateDirectory(Quickshell.env("XDG_STATE_HOME"), Quickshell.env("HOME"), "io.github.ltecosta.window-rules")
  readonly property string rulesPath: stateDir + "/rules.json"
  readonly property string fakeDir: Quickshell.env("FAKE_HYPRCTL_DIR")

  property int failures: 0
  property int step: -1
  property string stepName: ""
  property var waiting: null
  property var waitDeadline: 0

  Panel { id: panel }

  function check(condition, message) {
    if (!condition) failures++
    console.log("SMOKE " + (condition ? "ok" : "not ok") + " - panel " + stepName + ": " + message)
  }

  function ids() { return panel.rows.map(function(row) { return row.id }).join(",") }

  function captured(name, title) { return { rule: Model.newRule(name, []), warnings: [], title: title || "" } }

  // then(code) after an argv command; its own process, one at a time.
  function exec(argv, then) {
    tool.then = then
    tool.command = argv
    tool.running = true
  }

  // then() once predicate() holds; a check fails after `ms` otherwise.
  function waitFor(predicate, ms, what, then) {
    waitDeadline = Date.now() + ms
    waiting = { predicate: predicate, what: what, then: then }
  }

  // The first item under `item` for which pred(item) holds.
  function find(item, pred, depth) {
    if (!item || depth > 80) return null
    try { if (pred(item)) return item } catch (error) {}
    var lists = [item.children, item.data]
    for (var l = 0; l < lists.length; l++) {
      var kids = lists[l] || []
      for (var i = 0; i < kids.length; i++) {
        var found = find(kids[i], pred, depth + 1)
        if (found) return found
      }
    }
    return item.contentItem ? find(item.contentItem, pred, depth + 1) : null
  }

  function next() {
    step++
    if (step >= steps.length) { console.log("SMOKE done " + failures); Qt.quit(); return }
    stepName = steps[step].name
    steps[step].run()
  }

  property var steps: [
    { name: "open", run: function() {
      panel.open()
      root.waitFor(function() { return panel.mode === "list" && panel.rows.length === 3 }, 5000, "the list", function() {
        root.check(root.ids() === "a,b,c", "the list shows the file (" + root.ids() + ")")
        root.next()
      })
    } },

    { name: "delete after a reorder", run: function() {
      panel.ask("delete", 1)
      root.check(panel.confirmMessage().indexOf("Beta") >= 0, "the dialog names the rule asked about")
      // Another bar reorders the list while the dialog is open.
      root.exec(["cp", root.fakeDir + "/reordered.json", root.rulesPath], function() {
        root.waitFor(function() { return root.ids() === "b,a,c" }, 5000, "the reordered list", function() {
          root.check(panel.confirmMessage().indexOf("Beta") >= 0, "the dialog still names that rule")
          panel.answer(true)
          root.check(root.ids() === "a,c" && panel.listDirty, "that rule is deleted, not the one now at its index (" + root.ids() + ")")
          root.next()
        })
      })
    } },

    { name: "edits during a save", run: function() {
      panel.saveList()
      root.check(panel.saving, "the save is in flight")
      root.check(panel.editList(Model.moveRule(panel.workingRules, 0, 1)) === false && root.ids() === "a,c", "a list edit is ignored")
      panel.editRule(0)
      root.check(panel.editorRule === null, "no rule opens in the editor")
      panel.offerCaptured(root.captured("During"))
      root.check(panel.editorRule === null && panel.errorKey === "save.busy", "a capture is refused (" + panel.errorKey + ")")
      root.waitFor(function() { return !panel.saving }, 5000, "the save to end", function() {
        root.check(panel.draftRules === null && panel.noticeKey === "state.saved", "the save clears the draft it submitted (" + panel.noticeKey + ")")
        root.next()
      })
    } },

    { name: "captures by monitor", run: function() {
      Shared.putCapture(root.captured("Elsewhere"), "OTHER-9", Date.now())
      root.check(panel.receiveCapture() === false && panel.editorRule === null, "a capture for another monitor is not taken by an open panel")
      root.check(Shared.hasCapture("OTHER-9", Date.now()), "it stays for that monitor's panel")
      Shared.putCapture(root.captured("Here", "Here title"), panel.monitorName, Date.now())
      root.check(panel.receiveCapture() === true && panel.editorRule !== null && panel.editorRule.name === "Here",
        "a capture for this panel's monitor opens in its editor")
      root.check(!Shared.hasCapture(panel.monitorName, Date.now()), "and is taken once")
      root.next()
    } },

    { name: "current workspace and anchors", run: function() {
      var editor = root.find(panel, function(item) { return typeof item.setAnchor === "function" }, 0)
      var visibleRow = function(key) {
        var label = editor.strings.t(key)
        return root.find(editor, function(item) { return item.visible === true && item.title === label }, 0) !== null
      }
      root.check(editor !== null && panel.editorRule !== null, "the editor is open")
      var app = Model.clone(panel.editorRule)
      app.match.classes = ["org.example.Meeting"]
      panel.editorEdited(app, false)
      root.check(editor.targetOptions[1].value === "current" && editor.targetOptions[1].label === "Current workspace",
        "Open on lists Current workspace right after Anywhere")
      editor.setTarget("id")
      root.check(visibleRow("field.focus"), "Focus shows for a numbered workspace")
      editor.setTarget("current")
      root.check(JSON.stringify(panel.editorRule.workspace) === '{"type":"current"}', "Current workspace is written as its type alone ("
        + JSON.stringify(panel.editorRule.workspace) + ")")
      root.check(!visibleRow("field.focus"), "Focus is hidden for it")
      root.check(editor.check.ok, "the rule is valid (" + editor.check.status + ")")

      editor.setPosition("at")
      root.check(visibleRow("field.anchor") && editor.anchor === "top-left", "At shows the anchor row, from the top left")
      root.check(!("anchor" in panel.editorRule.position), "the default anchor is not written")
      panel.editorEdited(Object.assign(Model.clone(panel.editorRule), { position: { type: "at", x: 30, y: 22 } }), false)
      editor.setAnchor("bottom-right")
      root.check(JSON.stringify(panel.editorRule.position) === '{"type":"at","anchor":"bottom-right","x":30,"y":22}',
        "a new corner keeps X and Y (" + JSON.stringify(panel.editorRule.position) + ")")
      root.check(editor.check.ok, "the anchored rule is valid (" + editor.check.status + ")")
      editor.setPosition("center")
      root.check(JSON.stringify(panel.editorRule.position) === '{"type":"center"}' && !visibleRow("field.anchor"),
        "Center drops the anchor from the rule and hides its row")
      editor.setPosition("at")
      root.check(JSON.stringify(panel.editorRule.position) === '{"type":"at","anchor":"bottom-right","x":30,"y":22}',
        "switching back to At restores the anchor and offsets (" + JSON.stringify(panel.editorRule.position) + ")")
      editor.setAnchor("top-left")
      root.check(JSON.stringify(panel.editorRule.position) === '{"type":"at","x":30,"y":22}',
        "choosing the top left leaves anchor out (" + JSON.stringify(panel.editorRule.position) + ")")
      root.next()
    } },

    { name: "title changes", run: function() {
      var editor = root.find(panel, function(item) { return typeof item.setAnchor === "function" }, 0)
      var row = function(key) {
        var label = editor.strings.t(key)
        return root.find(editor, function(item) { return item.title === label && typeof item.toggled === "function" }, 0)
      }
      var changes = row("toggle.titleChanges"), initial = row("toggle.initial")
      var has = function() { return "titleChanges" in panel.editorRule.match }
      root.check(changes !== null && initial !== null, "the title change and Opened with rows are found")
      editor.setTitleMode("off")
      root.check(!changes.visible, "the title change row is hidden while Title is off")
      editor.setTitleMode("exact")
      panel.editorEdited(Object.assign(Model.clone(panel.editorRule), {
        match: Object.assign(Model.clone(panel.editorRule.match), { title: "Meeting compact view", initial: false })
      }), false)
      root.check(changes.visible, "it shows once a title is matched and Opened with is off")
      changes.toggled()
      root.check(panel.editorRule.match.titleChanges === true && editor.check.ok,
        "turning it on writes titleChanges and the rule is valid (" + editor.check.status + ")")
      panel.editorEdited(Object.assign(Model.clone(panel.editorRule), {
        match: Object.assign(Model.clone(panel.editorRule.match), { title: "" })
      }), false)
      root.check(changes.visible && !editor.check.ok && editor.check.field === "titleChanges"
        && editor.fieldError("titleChanges") === editor.strings.t("error.invalid-title-changes"),
        "an empty title keeps the row and shows its error under it (" + editor.check.field + ")")
      panel.editorEdited(Object.assign(Model.clone(panel.editorRule), {
        match: Object.assign(Model.clone(panel.editorRule.match), { title: "Meeting compact view" })
      }), false)
      changes.toggled()
      root.check(!has(), "turning it off leaves the key out")
      changes.toggled()
      initial.toggled()
      root.check(panel.editorRule.match.initial === true && !has() && !changes.visible && editor.check.ok,
        "Opened with clears it and hides the row (" + editor.check.status + ")")
      initial.toggled()
      changes.toggled()
      editor.setTitleMode("off")
      root.check(!has() && !changes.visible && editor.check.ok, "Title off clears it and hides the row (" + editor.check.status + ")")
      root.next()
    } },

    { name: "ignore maximize", run: function() {
      var editor = root.find(panel, function(item) { return typeof item.setAnchor === "function" }, 0)
      var row = function(key) {
        var label = editor.strings.t(key)
        return root.find(editor, function(item) { return item.title === label && typeof item.toggled === "function" }, 0)
      }
      var ignore = row("toggle.ignoreMaximize"), maximize = row("toggle.maximize")
      var written = function() { return Model.serializeDocument(null, [panel.editorRule], 1) }
      root.check(ignore !== null && maximize !== null && ignore.visible, "the Ignore app maximize requests row is shown")
      var siblings = maximize ? Array.prototype.slice.call(maximize.parent.children) : []
      root.check(ignore !== null && ignore.parent === maximize.parent && siblings.indexOf(ignore) === siblings.indexOf(maximize) + 1,
        "it sits right after Maximize")
      root.check(ignore.detail === editor.strings.t("toggle.ignoreMaximize.hint"), "it has its one-line detail")
      root.check(panel.editorRule.ignoreMaximize !== true && !ignore.checked && written().indexOf("ignoreMaximize") < 0,
        "it starts off and is not written")
      ignore.toggled()
      root.check(panel.editorRule.ignoreMaximize === true && ignore.checked && editor.check.ok,
        "turning it on sets the flag and the rule is valid (" + editor.check.status + ")")
      root.check(JSON.parse(written()).rules[0].ignoreMaximize === true, "it is written when on")
      maximize.toggled()
      root.check(panel.editorRule.maximize === true && editor.check.ok, "Maximize together with it is valid (" + editor.check.status + ")")
      maximize.toggled()
      ignore.toggled()
      root.check(panel.editorRule.ignoreMaximize === false && !ignore.checked && written().indexOf("ignoreMaximize") < 0,
        "turning it off leaves the key out of the file")
      root.next()
    } },

    { name: "a 33rd app", run: function() {
      var many = []
      for (var i = 0; i < Model.MAX_CLASSES; i++) many.push("app" + i)
      var rule = Model.clone(panel.editorRule)
      rule.match.classes = many
      panel.editorEdited(rule, false)
      var editor = root.find(panel, function(item) { return typeof item.addTypedApp === "function" }, 0)
      var field = root.find(editor, function(item) {
        return typeof item.placeholderText === "string" && item.placeholderText === editor.strings.t("field.apps.addPlaceholder")
      }, 0)
      root.check(editor !== null && field !== null, "the editor and its Add field are found")
      field.text = "extra"
      editor.addTypedApp()
      root.check(editor.appsFull && panel.editorRule.match.classes.length === Model.MAX_CLASSES && field.text === "extra",
        "Add refuses it with a notice and keeps the text")
      panel.closeEditor()
      root.next()
    } },

    { name: "reapply onto a full file", run: function() {
      root.exec(["cp", root.fakeDir + "/rules-199.json", root.rulesPath], function() {
        root.waitFor(function() { return panel.rows.length === 199 }, 5000, "199 rules", function() {
          panel.newRule()
          var rule = Model.clone(panel.editorRule)
          rule.name = "Kept"
          rule.match.classes = ["org.example.Kept"]
          panel.editorEdited(rule, true)
          // Another bar fills the last place before this save.
          root.exec(["cp", root.fakeDir + "/rules-200.json", root.rulesPath], function() {
            root.waitFor(function() { return JSON.parse(panel.stateIpc()).rules === 200 }, 5000, "the full file", function() {
              panel.saveEditor()
              root.waitFor(function() { return panel.mode === "conflict" && !panel.saving }, 5000, "the conflict", function() {
                root.check(panel.conflictRule !== null && panel.conflictRule.rule.name === "Kept", "the rule in the editor is kept")
                panel.reapplyConflict()
                root.check(panel.mode === "conflict" && panel.conflictRule !== null && panel.conflictRule.rule.name === "Kept",
                  "with no room, reapplying keeps the conflict view and the rule")
                root.check(panel.errorKey === "save.tooManyRules", "and says why (" + panel.errorKey + ")")
                panel.offerCaptured(root.captured("Hidden"))
                root.check(panel.editorRule === null && panel.draftRules === null && panel.conflictRule !== null
                  && panel.errorKey === "capture.conflict", "a capture under the conflict view is refused (" + panel.errorKey + ")")
                panel.discardConflict()
                panel.answer(true)
                root.check(panel.mode === "list" && panel.conflictRule === null, "discarding drops the rule")
                root.next()
              })
            })
          })
        })
      })
    } },

    { name: "invalid file", run: function() {
      root.exec(["truncate", "-s", "0", root.rulesPath], function() {
        root.waitFor(function() { return panel.mode === "invalid" }, 5000, "the invalid view", function() {
          root.check(panel.fileStateText("title") !== "" && panel.fileStateText("body") !== "", "the view has its title and body")
          panel.offerCaptured(root.captured("Hidden"))
          root.check(panel.editorRule === null && panel.draftRules === null && panel.errorKey === "save.notEditable",
            "a capture is refused, with no hidden editor or draft (" + panel.errorKey + ")")
          // Restore is offered on the empty file; another bar repairs it before the answer.
          panel.ask("restore", -1)
          root.exec(["cp", root.fakeDir + "/reordered.json", root.rulesPath], function() {
            root.waitFor(function() { return panel.mode === "list" }, 5000, "the repaired file", function() {
              panel.answer(true)
              root.waitFor(function() { return panel.errorKey !== "" && !panel.saving }, 5000, "the restore to end", function() {
                root.check(panel.errorKey === "restore.changed" && root.ids() === "b,a,c",
                  "the restore offered on the empty file is refused (" + panel.errorKey + ")")
                root.next()
              })
            })
          })
        })
      })
    } }
  ]

  Process {
    id: tool
    property var then: null
    onExited: function(exitCode, _status) {
      var then = tool.then
      tool.then = null
      var code = exitCode
      Qt.callLater(function() { if (then) then(code) })
    }
  }

  Timer {
    interval: 25
    repeat: true
    running: root.waiting !== null
    onTriggered: {
      var w = root.waiting
      if (w.predicate()) { root.waiting = null; w.then(); return }
      if (Date.now() > root.waitDeadline) {
        root.waiting = null
        root.check(false, "timed out waiting for " + w.what)
        console.log("SMOKE done " + root.failures)
        Qt.quit()
      }
    }
  }

  Component.onCompleted: next()
}
