# Changelog

## 1.1.0

### Panel
- **Open on** adds **Current workspace** (`{"type":"current"}`) right after **Anywhere**, with its own list glyph, `current` badge, and **Focus** hidden; it is not counted in the **DYNAMIC** summary tile.
- **Position > At** adds a **From** corner dropdown (**Top left**, **Top right**, **Bottom left**, **Bottom right**) with edge-aware **X** and **Y** detail lines (`From the left edge` / `From the right edge`, `From the top edge` / `From the bottom edge`); changing the corner keeps the offsets, and switching away from **At** and back restores both the corner and offsets.
- **STATE** adds the **Ignore app maximize requests** toggle (`ignoreMaximize`, detail `The app cannot maximize this window itself`) directly after **Maximize**; it starts off for new and captured rules, is shown for all rules (including `titleChanges` rules), does not conflict with **Maximize**, is validated as a boolean (`invalid-flag` after `noInitialFocus` and before `opacity`), and is written after `noInitialFocus` when enabled (omitted when `false`).
- The bar icon tooltip reads `Window Rules` with the summary line `Decide where and how windows open · Click: open the panel`.

### Matching
- Added the **Also when the title changes** toggle (`match.titleChanges`) in **MATCH**, shown while **Title** is not **Off** and **Opened with** is off, cleared automatically when turning **Title** to **Off** or **Opened with** on, and validated against an empty title or `match.initial: true` (`invalid-flag`).
- Writers omit `position.anchor` when `"top-left"`, `match.titleChanges` when `false`, and `ignoreMaximize` when `false`, keeping existing files byte-identical.

### Capture and IPC
- Floating-window capture measures **Position > At** from the corner nearest the window's center on its display (ties to top and left) using the monitor's logical size (`round(px / scale)`, swapped for odd `transform`), falling back to top-left when the display or window size is unknown and clamping negative offsets with `capture-position-clamped`.

### Loader
- `{"type":"current"}` emits `workspace = "unset"` in both the rule's own effects and its tag-matched re-registration (ignoring `follow`) and terminates the `window.open` candidate walk without moving the window, overriding every earlier matching rule's workspace.
- Anchored `at` positions emit Hyprland monitor-relative `move` expressions (`monitor_w-window_w-<x>` for right corners, `monitor_h-window_h-<y>` for bottom corners, plain numbers otherwise) and apply the same logical-size corner arithmetic in `reapply_position`.
- When a rule has `match.titleChanges: true`, the loader subscribes to `window.title`, `window.update_rules`, and `window.close` (requiring the 6 paths in `title_api`, including `hl.dsp.window.fullscreen_state`, on top of `required_api`, with `fullscreen`, `fullscreen_client`, and `mapped` in `required_fields.window`) and applies the static effects of each newly matching rule once per window, with dispatchers in rule order, when the title starts matching after opening. Each applied rule — and any `titleChanges` rule whose `window-rules:<id>` tag a window already carries on `window.title` without an applied mark — is marked with a separate `+window-rules-applied:<id>` tag that no rule matches (surviving reloads even after the title stops matching, while keeping `window-rules:<id>` tag-matched effects such as `opacity` following the title); a title change while a window is hidden (an inactive tab of a window group) is not seen, and the rule applies at its next title change while shown; a title change before the window maps is left to Hyprland's matching at map.
- On the title-change path, when newly applied rules set a layout, size, or position and none asks for fullscreen or maximize, the loader first returns a window with non-zero `fullscreen` or `fullscreen_client` state to the normal state via `hl.dsp.window.fullscreen_state({ internal = 0, client = 0, action = "set" })` so client-maximized windows can be floated, resized, and moved (rules requesting fullscreen or maximize, or setting none of layout, size, or position, leave the state alone). Resizing runs only when the window is floating after the layout step, monitor moves never take focus (`follow = false`), workspace moves honor `follow` for `id`, `special`, `monitor-slot`, and `resolver` targets (`current` stops the walk, `none` is skipped), and every effect runs independently so a raised error or `{ ok = false }` dispatcher result records `handler-failed` against that rule's `id` and `index` without stopping the remaining effects.
- When a workspace move dispatch fails (`{ ok = false }`, or raises an error on the title-change path) on either `window.open` (static fallback or dynamic target) or `window.title`, the window keeps its place without reapplying its position on the destination monitor or incrementing `counters.moved`.
- `ignoreMaximize: true` emits `suppress_event = "maximize"` in both the rule's own static effects and its tag-matched re-registration (not counted as dynamic). Hyprland reads it when the window maps and then blocks every maximize and un-maximize request from the app for the life of the window, so static float, size, and move hold; a rule that matches only after a title change gives no suppression at all. As with every other boolean effect flag (`fullscreen`, `maximize`, `pin`, `noInitialFocus`), `false` emits nothing; Hyprland accumulates `suppress_event` across matching rules and nothing can clear it once set, not even a hand-written Hyprland rule.

### Tests
- Added JS, Lua, conformance, and headless Quickshell smoke tests covering the `current` workspace target, anchored positions, nearest-corner capture, `match.titleChanges`, `ignoreMaximize`, and the Microsoft Teams compact meeting rules.

## 1.0.1

### Loader
- Rules keep their layout, size and position on windows that Omarchy floats with the `floating-window` tag (such as Bitwarden): each rule's effects also register matched by its own `window-rules:<id>` tag, after every rule, so Hyprland's second pass over tag-based rules no longer replaces them with the default 875×600 centered float.

### Panel
- The first summary tile keeps its left border under fractional display scaling: the scrolling area clips 2 px past the content on each side.

### Tests
- The stub contract check reads functions that newer Hyprland stubs declare outside the `HL.API` field list, such as `hl.on`.

## 1.0.0

### Panel
- Bar widget and keyboard-driven panel (`j`/`k`, `h`/`l`, `Ctrl+j`/`Ctrl+k`, `n`, `c`, `d`, `x`, `s`, Space, Enter, Tab, Escape), verified with Omarchy `4.5.0-3`.
- Status hero with quick-capture button, four summary tiles (**RULES**, **DYNAMIC**, **MOVED**, **ERRORS**), and compact rule rows with target glyphs, badges, and cursor-revealed actions.
- Sectioned rule editor (**MATCH**, **PLACEMENT**, **WINDOW**, **STATE**) with inline numeric steppers and view-specific pinned footer buttons.
- Pending list drafts for ordering, enabling, disabling, duplicating, and deleting rules before saving with a single reload.
- In-place repair flow when opening an invalid rule, marking reset fields and keeping valid and unknown fields.

### Matching
- **Apps** mode (default for captures and new rules) matching 1–32 exact window classes picked from open windows or added by class name without escaping, refusing a 33rd class with a notice.
- **Regex** mode for RE2 full-match patterns, supporting leading `(?i)`/`(?m)`/`(?s)` flags, `negative:` patterns, and approximate open-window match previews.
- **Title** matching (**Off**, **Exact**, **Regex**) and **Opened with** (`initial_class` / `initial_title`), compiled identically by `Model.js` and `hypr/schema.lua`.

### Capture and IPC
- `open`, `close`, and `toggle` IPC commands routed through `omarchy-shell shell summon|hide|toggle` for the focused monitor.
- Focused-window `capture` IPC reading the window and monitors before opening the panel and delivering the capture to the focused monitor's panel through `Shared.js`.
- Refusal of incoming captures with a notice while the panel shows the conflict, invalid-file, or unsupported-file view, or while a save is running; confirmation before replacing an unsaved rule in the editor.
- **Pick window** dropdown to pre-fill a rule from any open window's class, title, workspace or display slot, floating geometry, fullscreen/maximize state, and pin flag.

### Saving
- Atomic `rules.json` v1 storage (`0600` in a `0700` state directory) with a 200-rule limit, 1 MiB UTF-8 cap, and unknown-field preservation.
- Atomic `rules.lock` writer lock with atomic rename-and-recheck takeover of stale locks older than 30 seconds.
- Full-content conflict detection that keeps an in-editor rule for **Reapply my rule** (checking the 200-rule limit before clearing the conflict view).
- Read-only locking of list and editor edits while a save runs, keeping any draft version different from the submitted one.
- Delete and backup-restore confirmations checked against the frozen rule entry or file state shown when the dialog opened.
- Automatic `rules.json.bak` backup of the last valid file, with one-click restore in the panel (including for zero-byte files).

### Loader
- Hyprland Lua loader (`hypr/window-rules.lua`, `api_version = 1`) loaded under `pcall(dofile, ...)` so rules apply without the shell running.
- Static targets (workspace number, special workspace) and dynamic targets (display slot by monitor description and custom Lua resolvers registered with `register_resolver`).
- Per-rule `pcall` registration so a rule Hyprland refuses records `register-failed` while the remaining rules still load.
- Precedence walk with `workspace = "unset"` on dynamic rules, continuing past declining, missing, or failing resolvers and applying an earlier static target with static semantics (no sibling filter).
- Sibling focus rule for dynamic targets by `(pid, class)`, silent focus restoration preserving every monitor's regular workspace and visible special workspaces, independent position reapplication, backup fallback (`using-backup`), and public `move_window()`.

### Diagnostics
- `window_rules.describe()`, `omarchy-shell io.github.ltecosta.window-rules state`, and `hyprctl configerrors` integration.
- Automatic loader refresh at startup, on panel open, after saves, on Hyprland's `configreloaded` event, and on outside changes to `rules.json`.
- Per-rule and global loader errors in the panel, plus notes for revision mismatch, loader version mismatch, older loader schema, and newer loader API.
