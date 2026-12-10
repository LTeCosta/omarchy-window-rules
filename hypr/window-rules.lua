-- Hyprland Lua loader for io.github.ltecosta.window-rules (Lua 5.4+).

local M = {
  api_version = 1,
}

local MAX_BYTES = 1048576
local MAX_ERRORS = 200
local PLUGIN_ID = "io.github.ltecosta.window-rules"

local STATIC_CAPABILITIES = {
  "o.window",
}

local DYNAMIC_CAPABILITIES = {
  "o.workspaces.workspace_id",
  "o.workspaces.focus",
  "hl.on",
  "hl.dispatch",
  "hl.dsp.focus",
  "hl.dsp.window.move",
  "hl.dsp.workspace.move",
  "hl.get_workspace",
  "hl.get_monitor",
  "hl.get_windows",
  "hl.get_window",
  "hl.get_active_window",
  "hl.get_active_monitor",
  "hl.get_active_workspace",
}

-- Needed on top of the dynamic ones to apply rules with match.titleChanges
-- when a window's title changes after it opened.
local TITLE_CAPABILITIES = {
  "hl.dsp.window.float",
  "hl.dsp.window.resize",
  "hl.dsp.window.tag",
  "hl.dsp.window.pin",
  "hl.dsp.window.fullscreen",
  "hl.dsp.window.fullscreen_state",
}

M.required_api = DYNAMIC_CAPABILITIES
M.title_api = TITLE_CAPABILITIES

M.required_fields = {
  window = {
    "address",
    "class",
    "floating",
    "focus_history_id",
    "fullscreen",
    "fullscreen_client",
    "mapped",
    "monitor",
    "pid",
    "size",
    "tags",
    "workspace",
  },
  monitor = {
    "active_workspace",
    "height",
    "name",
    "scale",
    "transform",
    "width",
    "x",
    "y",
  },
  workspace = {
    "id",
    "monitor",
    "name",
    "special",
    "visible",
  },
}

local function script_dir()
  local info = debug.getinfo(1, "S")
  local source = info and info.source or ""
  if source:sub(1, 1) == "@" then
    source = source:sub(2)
  end
  return source:match("^(.+)/[^/]+$") or "."
end

local BASE_DIR = script_dir()
local json = dofile(BASE_DIR .. "/json.lua")
local schema = dofile(BASE_DIR .. "/schema.lua")

local function read_loader_version()
  local f = io.open(BASE_DIR .. "/../manifest.json", "rb")
  if not f then
    return "unknown"
  end
  local content = f:read(MAX_BYTES)
  f:close()
  if type(content) ~= "string" then
    return "unknown"
  end
  local ok, manifest = pcall(json.decode, content)
  if ok and type(manifest) == "table" and type(manifest.version) == "string" and manifest.version ~= "" then
    return manifest.version
  end
  return "unknown"
end

local LOADER_VERSION = read_loader_version()

local resolvers = {}
local subscriptions = {}
local rules_by_id = {}
-- Enabled rules with match.titleChanges, in rule order.
local title_rules = {}
-- Per window address: { pending = bool, handled = { [rule id] = true } }.
local title_seen = {}

local function new_state()
  return {
    revision = 0,
    rules_count = 0,
    dynamic_count = 0,
    counters = {
      opened = 0,
      matched = 0,
      moved = 0,
    },
    errors = {},
  }
end

local state = new_state()

local function default_rules_path()
  -- A relative XDG_STATE_HOME is invalid by the XDG spec and ignored, as Model.js does.
  local state_home = os.getenv("XDG_STATE_HOME")
  if not state_home or state_home:sub(1, 1) ~= "/" then
    state_home = (os.getenv("HOME") or "") .. "/.local/state"
  end
  return state_home .. "/omarchy/" .. PLUGIN_ID .. "/rules.json"
end

local function normalize_id(id)
  return (type(id) == "string" and id ~= "") and id or json.null
end

local function normalize_index(index)
  if type(index) == "number" then
    local n = math.tointeger(index)
    if n and n >= 1 then
      return n
    end
  end
  return json.null
end

local function has_error(id, code, index)
  local target_id = normalize_id(id)
  local target_index = normalize_index(index)
  for i = 1, #state.errors do
    local e = state.errors[i]
    if e.code == code and e.id == target_id and e.index == target_index then
      return true
    end
  end
  return false
end

-- Records one error per (rule id, rule index, code): a resolver that fails on
-- every window open reports once instead of filling the list, while separate
-- invalid rules keep their own entries with their 1-based index.
local function add_error(id, code, detail, index)
  if #state.errors >= MAX_ERRORS or has_error(id, code, index) then
    return
  end
  state.errors[#state.errors + 1] = {
    id = normalize_id(id),
    index = normalize_index(index),
    code = code,
    detail = tostring(detail or code),
  }
end

local function remove_subscriptions()
  local list = subscriptions
  subscriptions = {}
  for i = 1, #list do
    local sub = list[i]
    pcall(function()
      if type(sub.remove) == "function" then
        sub:remove()
      end
    end)
  end
end

local function subscribe(event, handler)
  subscriptions[#subscriptions + 1] = _G.hl.on(event, handler)
end

local function has_callable_path(path)
  local current = _G
  for segment in path:gmatch("[^%.]+") do
    local t = type(current)
    if t ~= "table" and t ~= "userdata" then
      return false
    end
    local ok, next_val = pcall(function()
      return current[segment]
    end)
    if not ok or next_val == nil then
      return false
    end
    current = next_val
  end
  return type(current) == "function"
end

local function check_capabilities(paths)
  for i = 1, #paths do
    local path = paths[i]
    if not has_callable_path(path) then
      return false, path
    end
  end
  return true, nil
end

-- Hyprland's move expression for one axis of an anchored position: a plain
-- number from the left or top edge, or the distance from the right or bottom
-- edge to the window's far edge. monitor_w/monitor_h are the monitor's logical
-- size and window_w/window_h the window's, and the result is monitor-relative.
local function move_part(from_far_edge, monitor_var, window_var, offset)
  if from_far_edge then
    return monitor_var .. "-" .. window_var .. "-" .. tostring(offset)
  end
  return offset
end

-- Whether an anchor measures x from the right edge and y from the bottom edge.
local function anchor_sides(anchor)
  return anchor == "top-right" or anchor == "bottom-right",
    anchor == "bottom-left" or anchor == "bottom-right"
end

local function build_effects(rule, allow_dynamic)
  local effects = {
    name = "window-rules/" .. rule.id,
    tag = "+window-rules:" .. rule.id,
  }

  local ws = rule.workspace
  if ws.type == "id" then
    local spec = tostring(ws.id)
    if not rule.follow then
      spec = spec .. " silent"
    end
    effects.workspace = spec
  elseif ws.type == "special" then
    local spec = "special:" .. ws.name
    if not rule.follow then
      spec = spec .. " silent"
    end
    effects.workspace = spec
  elseif ws.type == "current" then
    -- Cancel every earlier rule's workspace effect: the window stays on the
    -- active workspace of the monitor it opens on.
    effects.workspace = "unset"
  elseif allow_dynamic and (ws.type == "monitor-slot" or ws.type == "resolver") then
    -- Cancel any earlier static rule's workspace effect before window.open runs.
    effects.workspace = "unset"
  end

  if rule.layout == "tile" then
    effects.tile = true
  elseif rule.layout == "float" then
    effects.float = true
  end

  if rule.size ~= nil then
    effects.size = { rule.size[1], rule.size[2] }
  end

  if rule.position.type == "center" then
    effects.center = true
  elseif rule.position.type == "at" then
    local right, bottom = anchor_sides(rule.position.anchor)
    effects.move = {
      move_part(right, "monitor_w", "window_w", rule.position.x),
      move_part(bottom, "monitor_h", "window_h", rule.position.y),
    }
  end

  if rule.monitor ~= nil then
    effects.monitor = rule.monitor
  end

  if rule.fullscreen then
    effects.fullscreen = true
  end
  if rule.maximize then
    effects.maximize = true
  end
  if rule.pin then
    effects.pin = true
  end
  if rule.noInitialFocus then
    effects.no_initial_focus = true
  end
  -- Ignore the client's own maximize requests from map on (static: Hyprland
  -- reads it only when the window maps). Unrelated to `maximize`, which is
  -- the compositor's state.
  if rule.ignoreMaximize then
    effects.suppress_event = "maximize"
  end

  if rule.opacity ~= nil then
    effects.opacity = string.format("%g", rule.opacity)
  end

  return effects
end

-- The same effects, matched by the rule's own tag instead of its class and
-- title. Once a rule adds a tag, Hyprland applies the static rules that match
-- on tags again after every other rule, so a default such as Omarchy's
-- floating-window size would otherwise replace this rule's size and position.
-- Registered after every rule, these keep the plugin's last-match-wins order.
-- Returns nil when the rule has no effect besides its tag.
local function build_tag_effects(rule, allow_dynamic)
  local effects = build_effects(rule, allow_dynamic)
  effects.tag = nil
  effects.name = nil
  if next(effects) == nil then
    return nil
  end
  effects.name = "window-rules/" .. rule.id .. "/tagged"
  return effects
end

-- How the move helpers dispatch: window.open sends straight to hl.dispatch;
-- the title-change path passes a send that records failures against a rule.
local function default_send(action)
  return _G.hl.dispatch(action)
end

-- Whether a dispatch result says the action failed: Hyprland returns
-- { ok = false, error = ... } instead of raising.
local function dispatch_failed(res)
  return type(res) == "table" and res.ok == false
end

local function is_on_visible_workspace(window)
  return window ~= nil and window.workspace ~= nil and window.workspace.visible == true
end

-- The window focused before the one being moved. Hyprland may already have
-- focused the new window when window.open runs; then the previous one is the
-- other window on a visible workspace with the lowest focus history id
-- (open special workspaces included; hidden ones are skipped).
local function previous_window(moving_address)
  local hl_api = _G.hl
  local active = hl_api.get_active_window and hl_api.get_active_window()
  if active and active.address ~= moving_address and is_on_visible_workspace(active) then
    return active
  end
  local list = hl_api.get_windows and hl_api.get_windows()
  if type(list) ~= "table" then
    return nil
  end
  local best = nil
  for i = 1, #list do
    local candidate = list[i]
    local history = candidate.focus_history_id
    if candidate.address ~= moving_address and is_on_visible_workspace(candidate)
      and math.type(history) == "integer" and history >= 0
      and (not best or history < best.focus_history_id) then
      best = candidate
    end
  end
  return best
end

-- Remember the focused window, or the focused monitor when it shows no window,
-- and return a function that puts focus back there, along with the monitor
-- focus belongs to. Only a window on a visible workspace counts, an open
-- special workspace such as a drop-down console included: focusing a window on
-- a hidden special workspace would open it. The window's monitor is focused
-- first, so an open special workspace stays on its own monitor.
local function capture_focus(moving_address, send)
  send = send or default_send
  local hl_api = _G.hl
  local prev_win = previous_window(moving_address)
  local prev_mon = hl_api.get_active_monitor and hl_api.get_active_monitor()
  local prev_addr = nil
  if prev_win and prev_win.address and prev_win.address ~= moving_address
    and is_on_visible_workspace(prev_win) then
    prev_addr = prev_win.address
  end
  local prev_mon_name = prev_mon and prev_mon.name or nil
  local origin_mon_name = (prev_addr and prev_win.monitor and prev_win.monitor.name) or prev_mon_name
  -- Creating the target workspace focuses it, so without a window to return to
  -- the previous regular workspace is shown again.
  local prev_ws = hl_api.get_active_workspace and hl_api.get_active_workspace()
  local prev_ws_id = prev_ws and not prev_ws.special and math.type(prev_ws.id) == "integer"
    and prev_ws.id > 0 and prev_ws.id or nil

  local function restore(current_mon_hint)
    local win = prev_addr and hl_api.get_window and hl_api.get_window("address:" .. prev_addr)
    if win then
      local active_mon = hl_api.get_active_monitor and hl_api.get_active_monitor()
      local cur_mon_name = current_mon_hint or (active_mon and active_mon.name)
      if win.monitor and win.monitor.name and (not cur_mon_name or win.monitor.name ~= cur_mon_name) then
        send(hl_api.dsp.focus({ monitor = win.monitor.name }))
      end
      send(hl_api.dsp.focus({ window = "address:" .. prev_addr }))
      return
    end
    if prev_mon_name then
      send(hl_api.dsp.focus({ monitor = prev_mon_name }))
    end
    if prev_ws_id then
      send(hl_api.dsp.focus({ workspace = tostring(prev_ws_id) }))
    end
  end

  return restore, origin_mon_name
end

local function positive_number(value)
  return type(value) == "number" and value == value and value > 0 and value < math.huge
end

-- A monitor's logical size, as Hyprland derives it: HL.Monitor width and
-- height are physical mode pixels, swapped for a 90 or 270 degree transform
-- and divided by the scale. Returns nil when any of them is unknown.
local function monitor_logical_size(monitor)
  if monitor == nil then
    return nil
  end
  local w, h, scale = monitor.width, monitor.height, monitor.scale
  if not positive_number(w) or not positive_number(h) or not positive_number(scale) then
    return nil
  end
  if math.type(monitor.transform) == "integer" and monitor.transform % 2 == 1 then
    w, h = h, w
  end
  return math.floor(w / scale + 0.5), math.floor(h / scale + 0.5)
end

-- A window's size in logical px (HL.Window size is { x = w, y = h }).
local function window_size(window)
  local size = window and window.size
  if type(size) ~= "table" or type(size.x) ~= "number" or type(size.y) ~= "number" then
    return nil
  end
  return size.x, size.y
end

local function reapply_position(address, target, position, window, send)
  send = send or default_send
  if not position or position.type == "none" then
    return
  end
  if window ~= nil and window.floating == false then
    return
  end
  local hl_api = _G.hl
  local win_sel = "address:" .. address

  if position.type == "center" then
    if has_callable_path("hl.dsp.window.center") then
      send(hl_api.dsp.window.center({ window = win_sel }))
    end
  elseif position.type == "at" then
    local dest_mon = nil
    if target.monitor and hl_api.get_monitor then
      dest_mon = hl_api.get_monitor(target.monitor)
    end
    if not dest_mon and target.workspace ~= nil and hl_api.get_workspace then
      local dest_ws = hl_api.get_workspace(target.workspace)
      dest_mon = dest_ws and dest_ws.monitor
    end
    if not dest_mon and hl_api.get_window then
      local moved_win = hl_api.get_window(win_sel)
      dest_mon = moved_win and moved_win.monitor
    end

    local ox = (dest_mon and dest_mon.x) or 0
    local oy = (dest_mon and dest_mon.y) or 0
    local x, y = position.x, position.y
    local right, bottom = anchor_sides(position.anchor)
    if right or bottom then
      -- Measured from a far edge: this needs the destination monitor's logical
      -- size and the window's size; without them the window keeps its place.
      local mon_w, mon_h = monitor_logical_size(dest_mon)
      local win_w, win_h = window_size(hl_api.get_window and hl_api.get_window(win_sel))
      if not win_w then
        win_w, win_h = window_size(window)
      end
      if not mon_w or not win_w then
        return
      end
      if right then
        x = mon_w - win_w - x
      end
      if bottom then
        y = mon_h - win_h - y
      end
    end
    send(hl_api.dsp.window.move({
      x = ox + x,
      y = oy + y,
      relative = false,
      window = win_sel,
    }))
  end
end

local function move_window_internal(address, target, follow, position, window, send)
  send = send or default_send
  local hl_api = _G.hl
  local o_api = _G.o
  local ws_id = target.workspace
  local ws_str = tostring(ws_id)
  local restore_focus, origin_mon_name
  if not follow then
    restore_focus, origin_mon_name = capture_focus(address, send)
  end

  local existing = hl_api.get_workspace and hl_api.get_workspace(ws_id)
  local created = (existing == nil)

  -- Remember the regular workspace the target monitor showed before creating a
  -- workspace on it (its own monitor when the target names none), so a silent
  -- move leaves that monitor showing it, on another monitor or under an open
  -- special workspace such as a drop-down console on the same one.
  local dest_mon_name = target.monitor or origin_mon_name
  local dest_prev_ws_id = nil
  if not follow and created and dest_mon_name then
    local dest_mon = hl_api.get_monitor and hl_api.get_monitor(dest_mon_name)
    local dest_ws = dest_mon and dest_mon.active_workspace
    if dest_ws and not dest_ws.special and math.type(dest_ws.id) == "integer"
      and dest_ws.id > 0 and dest_ws.id ~= ws_id then
      dest_prev_ws_id = dest_ws.id
    end
  end

  if created then
    if target.slot and target.monitor and o_api and o_api.workspaces
      and type(o_api.workspaces.focus) == "function" then
      local action = o_api.workspaces.focus(target.slot, target.monitor)
      if type(action) == "function" then
        action()
      end
    else
      if target.monitor then
        send(hl_api.dsp.focus({ monitor = target.monitor }))
      end
      send(hl_api.dsp.focus({ workspace = ws_str }))
    end
  elseif target.monitor and (not existing.monitor or existing.monitor.name ~= target.monitor) then
    send(hl_api.dsp.workspace.move({
      workspace = ws_str,
      monitor = target.monitor,
    }))
  end

  local moved = send(hl_api.dsp.window.move({
    workspace = ws_str,
    follow = follow == true,
    window = "address:" .. address,
  }))

  if not follow and created then
    local switched_mon = nil
    if dest_prev_ws_id then
      local active_mon = hl_api.get_active_monitor and hl_api.get_active_monitor()
      if not active_mon or active_mon.name ~= dest_mon_name then
        send(hl_api.dsp.focus({ monitor = dest_mon_name }))
      end
      send(hl_api.dsp.focus({ workspace = tostring(dest_prev_ws_id) }))
      switched_mon = dest_mon_name
    end
    if restore_focus then
      restore_focus(switched_mon)
    end
  end

  -- A window the move left where it was keeps its place: the position
  -- belongs to the target's monitor.
  if dispatch_failed(moved) then
    return false
  end
  reapply_position(address, target, position, window, send)
  return true
end

-- Returns (has_sibling, sibling_on_target) among windows sharing (pid, class)
-- with a different address.
local function inspect_siblings(window, target_ws_id)
  local hl_api = _G.hl
  if type(hl_api.get_windows) ~= "function" or window.pid == nil then
    return false, false
  end
  local list = hl_api.get_windows()
  if type(list) ~= "table" then
    return false, false
  end
  local has_sibling = false
  local on_target = false
  for i = 1, #list do
    local other = list[i]
    if other.pid == window.pid and other.class == window.class and other.address ~= window.address then
      has_sibling = true
      if other.workspace and other.workspace.id == target_ws_id then
        on_target = true
        break
      end
    end
  end
  return has_sibling, on_target
end

-- Resolves a dynamic target. Returns a target table, or nil when the candidate
-- declines quietly or records an error (caller continues the candidate walk).
local function resolve_target(rule, index, window)
  local hl_api = _G.hl
  local o_api = _G.o
  local ws = rule.workspace

  if ws.type == "monitor-slot" then
    if type(hl_api.get_monitor) ~= "function" then
      return nil
    end
    local monitor = hl_api.get_monitor(ws.monitor)
    if not monitor or not monitor.name then
      return nil
    end
    local id = o_api.workspaces.workspace_id(monitor, ws.slot)
    local int_id = type(id) == "number" and math.tointeger(id) or nil
    if not int_id or int_id < 1 then
      return nil
    end
    return { workspace = int_id, monitor = monitor.name, slot = ws.slot }
  elseif ws.type == "resolver" then
    local entry = resolvers[ws.resolver]
    if not entry then
      add_error(rule.id, "resolver-missing", "resolver not registered: " .. ws.resolver, index)
      return nil
    end
    local ok, res = pcall(entry.resolve, ws.arg, window)
    if not ok then
      add_error(rule.id, "resolver-failed", tostring(res), index)
      return nil
    end
    -- nil declines quietly (no destination right now, such as a missing display).
    if res == nil then
      return nil
    end
    if type(res) ~= "table" then
      add_error(rule.id, "resolver-failed", "resolver did not return a table or nil", index)
      return nil
    end
    local int_id = type(res.workspace) == "number" and math.tointeger(res.workspace) or nil
    if not int_id or int_id < 1 then
      add_error(rule.id, "resolver-failed", "resolver returned an invalid workspace id", index)
      return nil
    end
    if res.monitor ~= nil and (type(res.monitor) ~= "string" or res.monitor == "") then
      add_error(rule.id, "resolver-failed", "resolver returned an invalid monitor name", index)
      return nil
    end
    return { workspace = int_id, monitor = res.monitor }
  end

  return nil
end

local function is_on_target(window, target)
  local ws = window.workspace
  if not ws then
    return false
  end
  if target.special then
    return ws.name == target.workspace
  end
  return ws.id == target.workspace
end

-- The static target of an id or special workspace rule.
local function static_target(rule)
  local ws = rule.workspace
  if ws.type == "special" then
    return { workspace = "special:" .. ws.name, special = true }
  end
  return { workspace = ws.id }
end

local function move_to_static(window, rule, target, position, send)
  send = send or default_send
  local moved = send(_G.hl.dsp.window.move({
    workspace = tostring(target.workspace),
    follow = rule.follow == true,
    window = "address:" .. window.address,
  }))
  if dispatch_failed(moved) then
    return
  end
  reapply_position(window.address, target, position, window, send)
  state.counters.moved = state.counters.moved + 1
end

-- The ids in a window's tags "<prefix>:<id>", with or without the "*" that
-- marks a tag a rule added.
local function tag_ids(window, prefix)
  local ids = {}
  local tags = window.tags
  if type(tags) == "table" then
    for i = 1, #tags do
      local tag = tags[i]
      if type(tag) == "string" then
        local clean = tag:gsub("%*$", "")
        if clean:sub(1, #prefix + 1) == prefix .. ":" and #clean > #prefix + 1 then
          ids[clean:sub(#prefix + 2)] = true
        end
      end
    end
  end
  return ids
end

-- A rule's own tag, which Hyprland adds while the rule matches.
local RULE_TAG = "window-rules"
-- The loader's mark that it applied a titleChanges rule to a window. It is a
-- tag of its own, which no rule matches: a rule's tag-matched copy (opacity and
-- the like) keeps following the rule's own tag, so the title, as at map.
local APPLIED_TAG = "window-rules-applied"

local function handle_window_open(window)
  -- Hyprland passes an HL.Window userdata, not a table; read its fields only.
  if window == nil or type(window.address) ~= "string" or window.address == "" then
    return
  end

  state.counters.opened = state.counters.opened + 1

  local candidates = {}
  local seen = {}
  local has_rule_tag = false
  local tags = window.tags
  if type(tags) == "table" then
    for i = 1, #tags do
      local tag = tags[i]
      if type(tag) == "string" then
        local clean = tag:gsub("%*$", "")
        local id = clean:match("^window%-rules:(.+)$")
        if id then
          has_rule_tag = true
          if not seen[id] then
            seen[id] = true
            local entry = rules_by_id[id]
            if entry then
              candidates[#candidates + 1] = entry
            end
          end
        end
      end
    end
  end

  if has_rule_tag then
    state.counters.matched = state.counters.matched + 1
  end

  if #candidates == 0 then
    return
  end

  table.sort(candidates, function(a, b)
    return a.index > b.index
  end)

  -- Effective position is independent of workspace target: the highest-index
  -- tagged rule whose position.type ~= "none".
  local effective_position = nil
  for i = 1, #candidates do
    local pos = candidates[i].rule.position
    if pos and pos.type ~= "none" then
      effective_position = pos
      break
    end
  end

  -- Target selection: walk tagged rules in index-descending order.
  -- Static target stops (Hyprland already applied it unless a later dynamic
  -- rule's workspace = "unset" cancelled it); a current target stops without
  -- a move; dynamic resolves and falls through to earlier candidates when it
  -- declines or fails.
  local winning_rule = nil
  local winning_kind = nil
  local target = nil
  local passed_dynamic = false
  for i = 1, #candidates do
    local candidate = candidates[i]
    if candidate.kind == "current" then
      -- Terminal: its workspace = "unset" (and that of any later dynamic rule
      -- that declined) kept the window on the active workspace, where it
      -- belongs; an earlier rule must not move it.
      return
    elseif candidate.kind == "static" then
      if not passed_dynamic then
        return
      end
      -- A later dynamic rule declined or failed, and its workspace = "unset"
      -- kept Hyprland from applying this static target: apply it here.
      winning_rule = candidate.rule
      winning_kind = "static"
      target = static_target(candidate.rule)
      break
    elseif candidate.kind == "dynamic" then
      passed_dynamic = true
      local resolved = resolve_target(candidate.rule, candidate.index, window)
      if resolved then
        winning_rule = candidate.rule
        winning_kind = "dynamic"
        target = resolved
        break
      end
    end
  end

  if not winning_rule or not target then
    return
  end

  if is_on_target(window, target) then
    return
  end

  if winning_kind == "static" then
    move_to_static(window, winning_rule, target, effective_position)
    return
  end

  local has_sibling, sibling_on_target = inspect_siblings(window, target.workspace)
  if has_sibling and not sibling_on_target then
    return
  end

  local follow = winning_rule.follow and not has_sibling
  if move_window_internal(window.address, target, follow, effective_position, window) then
    state.counters.moved = state.counters.moved + 1
  end
end

local function on_window_open(window)
  local ok, err = pcall(handle_window_open, window)
  if not ok then
    add_error(json.null, "handler-failed", tostring(err))
  end
end

-- A send for the move helpers on the title-change path: a raised error or a
-- failed result ({ ok = false }) is recorded against the rule, and the
-- remaining effects still run.
local function send_for(entry)
  return function(action)
    local ok, res = pcall(_G.hl.dispatch, action)
    if not ok then
      add_error(entry.rule.id, "handler-failed", tostring(res), entry.index)
      return { ok = false, error = tostring(res) }
    end
    if dispatch_failed(res) then
      add_error(entry.rule.id, "handler-failed", tostring(res.error or "dispatch failed"), entry.index)
    end
    return res
  end
end

-- Runs one effect of a rule applied on a title change; an error it raises
-- (building an action, reading the window) is recorded against the rule.
local function step(entry, fn)
  local ok, err = pcall(fn, send_for(entry))
  if not ok then
    add_error(entry.rule.id, "handler-failed", tostring(err), entry.index)
  end
end

-- The last entry (highest index) whose rule passes `pred`.
local function last_entry(entries, pred)
  for i = #entries, 1, -1 do
    if pred(entries[i].rule) then
      return entries[i]
    end
  end
  return nil
end

-- Applies the static effects of the titleChanges rules a window has just
-- started to match, with dispatchers. `entries` are in rule order, so where
-- several set the same effect the last one wins, as at map. Each rule is
-- first marked applied on the window. Every effect runs on its own: one that
-- fails is recorded against its rule and the others still apply.
local function apply_title_rules(window, entries)
  local hl_api = _G.hl
  local address = window.address
  local win_sel = "address:" .. address
  local function current_window()
    return (hl_api.get_window and hl_api.get_window(win_sel)) or window
  end

  for i = 1, #entries do
    local entry = entries[i]
    step(entry, function(send)
      send(hl_api.dsp.window.tag({ tag = "+" .. APPLIED_TAG .. ":" .. entry.rule.id, window = win_sel }))
    end)
  end

  -- A client may maximize or fullscreen its own window (Electron apps restore
  -- a maximized state), and Hyprland refuses to move or resize such a window.
  -- When the rules place the window and do not ask for fullscreen or maximize
  -- themselves, return it to the normal state first, internal and client
  -- modes both, as a rule's float, size and position would leave it at map.
  local places = last_entry(entries, function(r)
    return r.layout ~= "default" or r.size ~= nil or r.position.type ~= "none"
  end)
  local wants_full = last_entry(entries, function(r) return r.fullscreen or r.maximize end)
  if places and not wants_full then
    step(places, function(send)
      local current = current_window()
      local internal_mode = tonumber(current.fullscreen) or 0
      local client_mode = tonumber(current.fullscreen_client) or 0
      if internal_mode ~= 0 or client_mode ~= 0 then
        send(hl_api.dsp.window.fullscreen_state({ internal = 0, client = 0, action = "set", window = win_sel }))
      end
    end)
  end

  local layout = last_entry(entries, function(r) return r.layout ~= "default" end)
  if layout then
    step(layout, function(send)
      send(hl_api.dsp.window.float({ action = layout.rule.layout == "float" and "on" or "off", window = win_sel }))
    end)
  end

  -- At map Hyprland sizes a tiled window only as its pseudo size; resizing a
  -- tiled window would move its split and its neighbours.
  local size = last_entry(entries, function(r) return r.size ~= nil end)
  if size then
    step(size, function(send)
      if current_window().floating ~= false then
        send(hl_api.dsp.window.resize({ x = size.rule.size[1], y = size.rule.size[2], relative = false, window = win_sel }))
      end
    end)
  end

  -- The monitor comes before the position, so an anchored position is
  -- measured on the monitor the window ends up on. It never takes focus: the
  -- title can change while the user works in another window.
  local monitor = last_entry(entries, function(r) return r.monitor ~= nil end)
  if monitor then
    step(monitor, function(send)
      send(hl_api.dsp.window.move({ monitor = monitor.rule.monitor, follow = false, window = win_sel }))
    end)
  end

  local placed = last_entry(entries, function(r) return r.position.type ~= "none" end)
  local position = placed and placed.rule.position or nil
  if placed then
    step(placed, function(send)
      local current = current_window()
      local mon = current.monitor
      reapply_position(address, { monitor = mon and mon.name or nil }, position, current, send)
    end)
  end

  -- Hyprland pins floating windows only.
  local pin = last_entry(entries, function(r) return r.pin end)
  if pin then
    step(pin, function(send)
      if current_window().floating ~= false then
        send(hl_api.dsp.window.pin({ action = "on", window = win_sel }))
      end
    end)
  end

  local full = last_entry(entries, function(r) return r.fullscreen or r.maximize end)
  if full then
    step(full, function(send)
      send(hl_api.dsp.window.fullscreen({
        mode = full.rule.fullscreen and "fullscreen" or "maximized",
        action = "set",
        window = win_sel,
      }))
    end)
  end

  -- Workspace target, last match first: current stops without a move (it is
  -- already on the active workspace), a static target moves the window, a
  -- dynamic one resolves and falls through to earlier rules when it declines.
  -- Every moving target is one the editor offers Focus for, so the rule's
  -- follow applies.
  for i = #entries, 1, -1 do
    local entry = entries[i]
    local rule = entry.rule
    if entry.kind == "current" then
      return
    end
    local done = false
    step(entry, function(send)
      local target = nil
      if entry.kind == "static" then
        target = static_target(rule)
      elseif entry.kind == "dynamic" then
        target = resolve_target(rule, entry.index, window)
      end
      if not target then
        return
      end
      done = true
      local current = current_window()
      if is_on_target(current, target) then
        return
      end
      if entry.kind == "static" then
        move_to_static(current, rule, target, position, send)
      else
        if move_window_internal(address, target, rule.follow == true, position, current, send) then
          state.counters.moved = state.counters.moved + 1
        end
      end
    end)
    if done then
      return
    end
  end
end

-- window.title runs before Hyprland matches the window's rules against the
-- new title. Remember the titleChanges rules that the loader already applied
-- (its mark survives a reload) or whose tag the window already carries (they
-- matched at map or before this change and are never applied again; they get
-- the mark too, so a reload after the title stops matching does not apply
-- them a second time), and wait for the window.update_rules that follows.
--
-- A title change before the window maps is ignored: Hyprland applies the
-- rules that match at map itself. Hyprland does not match the rules of a
-- hidden window (an inactive member of a group) again on a title change, and
-- showing it re-checks only its group and workspace rules
-- (WindowRuleApplicator::propertiesChanged, Group.cpp in 0.57.2); no
-- window.update_rules follows, so such a rule applies only once Hyprland
-- matches it, at the window's next title change while it is shown.
local function handle_window_title(window)
  if window == nil or type(window.address) ~= "string" or window.address == "" then
    return
  end
  local seen = title_seen[window.address]
  if window.mapped == false then
    if seen then
      seen.pending = false
    end
    return
  end
  if not seen then
    seen = { pending = false, handled = {} }
    title_seen[window.address] = seen
  end
  -- The mark's own tag dispatch makes Hyprland update the rules; nothing is
  -- pending until the marks are out.
  seen.pending = false
  local carried = tag_ids(window, RULE_TAG)
  local applied = tag_ids(window, APPLIED_TAG)
  local to_mark = {}
  for i = 1, #title_rules do
    local entry = title_rules[i]
    local id = entry.rule.id
    if applied[id] then
      seen.handled[id] = true
    elseif carried[id] then
      seen.handled[id] = true
      to_mark[#to_mark + 1] = entry
    end
  end
  for i = 1, #to_mark do
    local entry = to_mark[i]
    step(entry, function(send)
      send(_G.hl.dsp.window.tag({ tag = "+" .. APPLIED_TAG .. ":" .. entry.rule.id, window = "address:" .. window.address }))
    end)
  end
  seen.pending = true
end

-- After a title change Hyprland has tagged the window with every rule whose
-- class and title now match: apply the titleChanges rules that are new.
local function handle_window_update_rules(window)
  if window == nil or type(window.address) ~= "string" or window.address == "" then
    return
  end
  local seen = title_seen[window.address]
  if not seen or not seen.pending then
    return
  end
  seen.pending = false
  if window.mapped == false then
    return
  end
  local carried = tag_ids(window, RULE_TAG)
  local entries = {}
  for i = 1, #title_rules do
    local entry = title_rules[i]
    local id = entry.rule.id
    if carried[id] and not seen.handled[id] then
      seen.handled[id] = true
      entries[#entries + 1] = entry
    end
  end
  if #entries > 0 then
    apply_title_rules(window, entries)
  end
end

local function handle_window_close(window)
  if window ~= nil and type(window.address) == "string" then
    title_seen[window.address] = nil
  end
end

local function guarded(handler)
  return function(window)
    local ok, err = pcall(handler, window)
    if not ok then
      add_error(json.null, "handler-failed", tostring(err))
    end
  end
end

local function register_resolver_impl(name, spec)
  if type(name) ~= "string" or #name < 1 or #name > 32 or not name:match("^[a-z0-9-]+$") then
    return false
  end
  if type(spec) ~= "table" or type(spec.resolve) ~= "function" then
    return false
  end

  resolvers[name] = {
    name = name,
    label = (type(spec.label) == "string" and spec.label ~= "") and spec.label or name,
    arg_label = (type(spec.arg_label) == "string") and spec.arg_label or "",
    resolve = spec.resolve,
  }
  return true
end

function M.register_resolver(name, spec)
  local ok, res = pcall(register_resolver_impl, name, spec)
  if not ok then
    return false
  end
  return res
end

local function read_and_validate_file(file_path)
  local f, open_err, open_errno = io.open(file_path, "rb")
  if not f then
    if open_errno == 2 or (type(open_err) == "string" and open_err:find("No such file", 1, true)) then
      return false, nil, nil, nil, nil, true
    end
    return false, nil, nil, "file-unreadable", open_err or "cannot open rules file", false
  end

  local content, read_err = f:read(MAX_BYTES + 1)
  f:close()
  if content == nil and read_err ~= nil then
    return false, nil, nil, "file-unreadable", read_err, false
  end

  content = content or ""
  if #content > MAX_BYTES then
    return false, nil, nil, "file-too-large", "rules file exceeds 1 MiB limit", false
  end

  local doc, decode_err = json.decode(content, { max_bytes = MAX_BYTES, max_depth = 64 })
  if doc == nil then
    return false, nil, nil, "invalid-json", decode_err or "invalid JSON", false
  end

  local validation = schema.validate_document(doc)
  if validation.file ~= "ok" then
    return false, nil, nil, validation.file, "invalid rules file: " .. validation.file, false
  end

  return true, doc, validation, nil, nil, false
end

local function load_impl(path)
  remove_subscriptions()
  rules_by_id = {}
  title_rules = {}
  title_seen = {}
  state = new_state()

  local rules_path = (type(path) == "string" and path ~= "") and path or default_rules_path()
  local ok, doc, validation, err_code, err_detail, is_missing = read_and_validate_file(rules_path)
  if is_missing then
    return true
  end

  if not ok then
    local bak_ok, bak_doc, bak_validation = read_and_validate_file(rules_path .. ".bak")
    if bak_ok then
      doc = bak_doc
      validation = bak_validation
      add_error(json.null, "using-backup", err_code)
    else
      add_error(json.null, err_code, err_detail)
      return false
    end
  end

  state.revision = (doc.revision ~= nil and math.tointeger(doc.revision)) or 0

  local has_static, missing_static = check_capabilities(STATIC_CAPABILITIES)
  if not has_static then
    add_error(json.null, "capability-missing", "missing capability: " .. missing_static)
    return false
  end

  local has_dynamic, missing_dynamic = check_capabilities(DYNAMIC_CAPABILITIES)
  if not has_dynamic then
    add_error(json.null, "capability-missing", "missing capability: " .. missing_dynamic)
  end

  local o_api = _G.o
  local tagged = {}
  for i = 1, #validation.rules do
    local entry = validation.rules[i]
    if entry.status ~= "ok" then
      local raw = doc.rules[i]
      local raw_id = (type(raw) == "table" and type(raw.id) == "string" and raw.id ~= "") and raw.id or json.null
      add_error(raw_id, entry.status, "rule validation failed: " .. entry.status, i)
    else
      local rule = entry.rule
      if rule.enabled then
        local reg_ok, reg_err = pcall(o_api.window, schema.compile_match(rule.match), build_effects(rule, has_dynamic))
        if not reg_ok then
          add_error(rule.id, "register-failed", tostring(reg_err), i)
        else
          state.rules_count = state.rules_count + 1

          local tag_effects = build_tag_effects(rule, has_dynamic)
          if tag_effects then
            tagged[#tagged + 1] = { index = i, id = rule.id, effects = tag_effects }
          end

          local ws_type = rule.workspace.type
          if ws_type == "id" or ws_type == "special" then
            rules_by_id[rule.id] = { index = i, kind = "static", rule = rule }
          elseif ws_type == "current" then
            rules_by_id[rule.id] = { index = i, kind = "current", rule = rule }
          elseif ws_type == "monitor-slot" or ws_type == "resolver" then
            if ws_type == "resolver" and not resolvers[rule.workspace.resolver] then
              add_error(rule.id, "resolver-missing", "resolver not registered: " .. rule.workspace.resolver, i)
            end
            if has_dynamic then
              rules_by_id[rule.id] = { index = i, kind = "dynamic", rule = rule }
              state.dynamic_count = state.dynamic_count + 1
            else
              rules_by_id[rule.id] = { index = i, kind = "none", rule = rule }
            end
          else
            rules_by_id[rule.id] = { index = i, kind = "none", rule = rule }
          end
          if rule.match.titleChanges then
            title_rules[#title_rules + 1] = rules_by_id[rule.id]
          end
        end
      end
    end
  end

  for i = 1, #tagged do
    local entry = tagged[i]
    local reg_ok, reg_err = pcall(o_api.window, { tag = "window-rules:" .. entry.id }, entry.effects)
    if not reg_ok then
      add_error(entry.id, "register-failed", tostring(reg_err), entry.index)
    end
  end

  if has_dynamic and state.dynamic_count > 0 then
    subscribe("window.open", on_window_open)
  end

  -- Rules with titleChanges stay registered natively (they apply when the
  -- title already matches at map); applying them on a later title change
  -- needs the title capabilities as well as the dynamic ones.
  if #title_rules > 0 and has_dynamic then
    local has_title, missing_title = check_capabilities(TITLE_CAPABILITIES)
    if not has_title then
      add_error(json.null, "capability-missing", "missing capability: " .. missing_title)
    else
      subscribe("window.title", guarded(handle_window_title))
      subscribe("window.update_rules", guarded(handle_window_update_rules))
      subscribe("window.close", guarded(handle_window_close))
    end
  end

  return true
end

function M.load(path)
  local ok, res = pcall(load_impl, path)
  if not ok then
    add_error(json.null, "handler-failed", tostring(res))
    return false
  end
  return res
end

local function build_describe_payload(loader_version, current_state, resolver_list, error_list)
  return {
    loaded = true,
    api = M.api_version,
    loaderVersion = loader_version,
    schema = 1,
    revision = current_state.revision,
    rules = current_state.rules_count,
    dynamic = current_state.dynamic_count,
    counters = {
      opened = current_state.counters.opened,
      matched = current_state.counters.matched,
      moved = current_state.counters.moved,
    },
    resolvers = resolver_list,
    errors = error_list,
  }
end

local function describe_impl()
  local resolver_names = {}
  for name in pairs(resolvers) do
    resolver_names[#resolver_names + 1] = name
  end
  table.sort(resolver_names)

  local resolver_list = setmetatable({}, json.array_mt)
  for i = 1, #resolver_names do
    local r = resolvers[resolver_names[i]]
    resolver_list[i] = {
      name = r.name,
      label = r.label,
      argLabel = r.arg_label,
    }
  end

  local error_list = setmetatable({}, json.array_mt)
  for i = 1, #state.errors do
    local e = state.errors[i]
    error_list[i] = {
      id = e.id,
      index = e.index,
      code = e.code,
      detail = e.detail,
    }
  end

  return json.encode(build_describe_payload(LOADER_VERSION, state, resolver_list, error_list))
end

function M.describe()
  local ok, res = pcall(describe_impl)
  if not ok then
    local fallback_payload = build_describe_payload(
      "unknown",
      new_state(),
      setmetatable({}, json.array_mt),
      setmetatable({}, json.array_mt)
    )
    local ok_fallback, encoded = pcall(json.encode, fallback_payload)
    if ok_fallback then
      return encoded
    end
    return "{}"
  end
  return res
end

local function move_window_impl(address, target, follow)
  if type(address) ~= "string" or address == "" then
    return false
  end
  if type(target) ~= "table" then
    return false
  end
  local ws_id = type(target.workspace) == "number" and math.tointeger(target.workspace) or nil
  if not ws_id or ws_id < 1 then
    return false
  end
  if target.monitor ~= nil and (type(target.monitor) ~= "string" or target.monitor == "") then
    return false
  end
  if target.slot ~= nil then
    local slot = type(target.slot) == "number" and math.tointeger(target.slot) or nil
    if not slot or slot < 1 then
      return false
    end
  end

  local has_dynamic, missing_dynamic = check_capabilities(DYNAMIC_CAPABILITIES)
  if not has_dynamic then
    add_error(json.null, "capability-missing", "missing capability: " .. missing_dynamic)
    return false
  end

  move_window_internal(address, {
    workspace = ws_id,
    monitor = target.monitor,
    slot = target.slot and math.tointeger(target.slot) or nil,
  }, follow ~= false, nil, nil)
  return true
end

function M.move_window(address, target, follow)
  local ok, res = pcall(move_window_impl, address, target, follow)
  if not ok then
    add_error(json.null, "handler-failed", tostring(res))
    return false
  end
  return res
end

_G.window_rules = M

return M
