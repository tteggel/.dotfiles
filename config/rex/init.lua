-- The WSL server runs these actions; Windows can register forwarding wrappers.
-- Inspect the connected build with `rex -C THOMBC actions --json`.
local action = ... or rex.action
local terminal = "com.superlogical.terminal"
-- Headerless summary strips fit one text row at the Windows workspace size.
local collapsed_tool_height = 0.015
local expanded_tool_height = 1 - 2 * collapsed_tool_height
-- Each keyboard resize moves a divider this far, within these ratio limits.
local resize_step = 0.05
local min_ratio, max_ratio = 0.04, 0.96
local tool_labels = { "Git", "Yazi", "Terminal" }

local function is_collapsed(height)
  return height <= collapsed_tool_height + 0.000001
end

local function is_tool(label)
  for _, tool in ipairs(tool_labels) do
    if tool == label then return true end
  end
  return false
end

local function checked(result, err)
  if result == nil then error(err or "Rex request failed", 0) end
  return result
end

local function cwd_for(ctx, args)
  local cwd = args and args.cwd
  local home = os.getenv("HOME")
  if not cwd and ctx.block_id then
    local process = rex.block.call(terminal, "process", { block_id = ctx.block_id })
    cwd = process and ((process.foreground and process.foreground.cwd)
      or (process.child and process.child.cwd))
    home = process and process.home or home
  end
  if not cwd or cwd == "" or cwd == "~" then cwd = home end
  if not cwd then error("Open a WSL terminal before choosing a project", 0) end
  if cwd:sub(1, 2) == "~/" then cwd = home .. "/" .. cwd:sub(3) end
  return cwd
end

local function pane(label, cwd, command)
  return { block = {
    flavor = terminal .. ".shell",
    label = label,
    options = { cwd = cwd, command = command },
  } }
end

local function new_window(ctx, args, label, command)
  local result = checked(rex.session.new_window{
    session_id = ctx.session_id,
    window_label = label,
    layout = pane(label, cwd_for(ctx, args), command),
  })
  if ctx.client_id then rex.client.queue("client.tab.goto", { index = -1 }) end
  return result
end

local function find_block(window, id)
  for _, layer in ipairs(window.layers) do
    for _, block in ipairs(layer.blocks) do
      if block.block_id == id then return block, layer end
    end
  end
end

-- The window an action applies to, the one holding ctx's pane or else the
-- active window, and the session view it came from.
local function window_for(ctx)
  local view = checked(rex.session.view{})
  local window, active_window
  for _, candidate in ipairs(view.windows) do
    if candidate.window_id == view.active_window_id then active_window = candidate end
    if find_block(candidate, ctx.block_id) then window = candidate end
  end
  return window or active_window, view
end

local function each_leaf(node, fn)
  if node.block_id then fn(node)
  elseif node.split then
    each_leaf(node.split.before, fn)
    each_leaf(node.split.after, fn)
  end
end

local function leaf_ids(node)
  local result = {}
  each_leaf(node, function(leaf) result[#result + 1] = leaf.block_id end)
  return result
end

-- Save history across config reloads/reconnects and server restarts, which
-- keep session and window IDs. Each session has its own file, so actions in
-- different sessions never overwrite each other's changes. Separate test state
-- is supplied by the CLI regression runner; no terminal content is saved.
local function state_dir()
  return os.getenv("REX_WORKSPACE_STATE") or
    ((os.getenv("XDG_STATE_HOME") or os.getenv("HOME") .. "/.local/state") .. "/rex/workspace")
end

local function state_file(session_id)
  return state_dir() .. "/" .. session_id .. ".json"
end

-- A session's saved state, and whether it has saved any yet.
local function load_workspace_state(session_id)
  local file = io.open(state_file(session_id), "r")
  if not file then return { windows = {} }, false end
  local state = rex.json.decode(file:read("*a"))
  file:close()
  return state or { windows = {} }, true
end

local function logical_id(ws, id)
  for live, tool in pairs(ws.tools) do
    if tool.summary_id == id then return live end
  end
  return id
end

local function load_workspace(session_id, window)
  local state, saved = load_workspace_state(session_id)
  local ws = state.windows[window.window_id] or { tools = {}, history = {} }
  state.windows[window.window_id] = ws
  for _, layer in ipairs(window.layers) do
    if layer.kind == "tiled" then
      for _, block in ipairs(layer.blocks) do
        local id = block.block_id
        if is_tool(block.label) and logical_id(ws, id) == id and not ws.tools[id] then
          ws.tools[id] = { label = block.label }
        end
      end
    end
  end
  return ws, state, saved
end

-- Forget this session's windows that have closed.
local function prune_windows(state, view)
  local open = {}
  for _, window in ipairs(view.windows) do open[window.window_id] = true end
  for id in pairs(state.windows) do
    if not open[id] then state.windows[id] = nil end
  end
end

-- Delete the files of sessions that have ended. List the files before the
-- sessions, so a session that starts in between cannot lose its first save.
local function forget_ended_sessions(dir)
  local files = rex.exec({ "ls", dir })
  local list = files and files.ok and rex.call("session.list", {})
  if not list then return end
  local live = {}
  for _, session in ipairs(list.sessions) do live[session.session_id] = true end
  for name in files.stdout:gmatch("[^\n]+") do
    local session = name:match("^(.-)%.json")
    if session and not live[session] then os.remove(dir .. "/" .. name) end
  end
end

-- Write this session's saved state, if the action changed it. Only its first
-- save looks for ended sessions, so other saves make no extra requests.
local function save_workspace(w)
  if not w.dirty then return end
  prune_windows(w.state, w.view)
  local dir, path = state_dir(), state_file(w.view.session_id)
  local file = io.open(path .. ".tmp", "w")
  if not file then
    checked(rex.exec({ "mkdir", "-p", dir }))
    file = assert(io.open(path .. ".tmp", "w"))
  end
  assert(file:write(checked(rex.json.encode(w.state))))
  assert(file:close())
  assert(os.rename(path .. ".tmp", path))
  if not w.saved then forget_ended_sessions(dir) end
  w.dirty, w.saved = false, true
end

-- The workspace an action applies to: its `ctx`, the session `view`, the
-- `window`, that window's saved workspace `ws` within the session's saved
-- `state`, whether the session had `saved` any, and `id`, the logical ID of the
-- pane the action targets. Nil outside any window.
-- Set `dirty` after changing `ws`, and refresh after changing the layout.
-- The first sync fetches `blocks`, each block's placement by ID, and whatever
-- then adds, closes, places or detaches a block records it there, so an action
-- asks Rex once. Another client's changes meanwhile wait for the next action.
local function open_workspace(ctx)
  local window, view = window_for(ctx)
  if not window then return nil end
  local ws, state, saved = load_workspace(view.session_id, window)
  return { ctx = ctx, view = view, window = window, ws = ws, state = state, saved = saved,
    id = logical_id(ws, ctx.block_id or window.focused_block_id) }
end

-- Read the workspace's window again after changing its layout or focus.
-- Returns whether the window is still open.
local function refresh(w)
  w.view = checked(rex.session.view{})
  for _, window in ipairs(w.view.windows) do
    if window.window_id == w.window.window_id then
      w.window = window
      return true
    end
  end
end

-- Run fn() on workspace w, then save w's state once if fn changed it. Save
-- even if fn fails partway, so a new summary's pairing outlives a failed swap.
local function update_workspace(w, fn)
  local ok, result = pcall(fn)
  save_workspace(w)
  if not ok then error(result, 0) end
  return result
end

local function window_rects(window)
  local result = {}
  for _, layer in ipairs(window.layers) do
    each_leaf(layer.layout, function(leaf) result[leaf.block_id] = leaf.rect end)
  end
  return result
end

local function visible_id(window, ws, id)
  local rects = window_rects(window)
  if rects[id] then return id end
  local tool = ws.tools[id]
  return tool and tool.summary_id and rects[tool.summary_id] and tool.summary_id or nil
end

-- Whether block `id` has focus in the session's active window.
local function has_focus(w, id)
  return w.window.focused_block_id == id and w.window.window_id == w.view.active_window_id
end

-- Focus whichever of logical `id` and its summary is visible. A block that
-- already has focus in the active window is left alone.
local function focus_visible(w, id)
  local visible = visible_id(w.window, w.ws, id)
  if visible and not has_focus(w, visible) then
    checked(rex.session.focus_block{ session_id = w.ctx.session_id, block_id = visible })
    w.window.focused_block_id, w.view.active_window_id = visible, w.window.window_id
  end
end

-- The tests' overrides, passed on to summaries and the actions they run.
local function override_env()
  local env = {}
  for _, name in ipairs({ "REX_WORKSPACE_CONFIG", "REX_WORKSPACE_STATE", "REX_WORKSPACE_SUMMARY" }) do
    env[name] = os.getenv(name)
  end
  return next(env) and env or nil
end

-- `w` must be synced, so its block list can record the swap.
local function replace_block(w, before, after)
  -- Wrap only this leaf, then remove it. All surrounding dividers retain their
  -- IDs and exact ratios, and both programs remain alive throughout the swap.
  checked(rex.session.move_block{
    session_id = w.ctx.session_id, block_id = after, anchor_block_id = before,
    direction = "horizontal", side = "after", ratio = 0.5,
  })
  checked(rex.session.detach_block{ session_id = w.ctx.session_id, block_id = before })
  w.blocks[after], w.blocks[before] = "placed", "detached"
end

-- Summary terminals occupy collapsed slots. The real terminals are detached,
-- so a tiny pane never makes a full-screen program redraw at an unusable size.
-- Refreshes the window only if it changed anything; callers restore focus.
local function sync_summaries(w)
  local ctx, ws = w.ctx, w.ws
  local rects = window_rects(w.window)
  local changed = false
  if not w.blocks then
    w.blocks = {}
    for _, block in ipairs(checked(rex.session.list_blocks{}).blocks) do
      w.blocks[block.block_id] = block.placement
    end
  end
  local present = w.blocks
  for live, tool in pairs(ws.tools) do
    local summary = tool.summary_id
    if not present[live] or (summary and not present[summary]) then
      -- Closing a visible summary closes its hidden terminal as well. The
      -- renderer handles mouse closes; this also reconciles reloads and races.
      if present[live] == "detached" then
        rex.call("block.close", { session_id = ctx.session_id, block_id = live })
        present[live] = nil
      end
      if summary and present[summary] then
        rex.call("block.close", { session_id = ctx.session_id, block_id = summary })
        present[summary] = nil
      end
      ws.tools[live], w.dirty, changed = nil, true, true
    else
      local visible = rects[live] and live or summary
      local rect = visible and rects[visible]
      if rect then
        local collapsed = is_collapsed(rect[4])
        if collapsed and visible == live then
          if not summary then
            -- A summary that exits starts again, so its strip only goes when
            -- something closes it. Closing it hangs up the loop, and the
            -- summary closes the tool it hid (above, if that fails); a crash
            -- must not look like that and take the user's hidden program.
            -- rex-summary (home/rex.nix) packages config/rex/summary.py. The
            -- tests set REX_WORKSPACE_SUMMARY to run their checkout's copy.
            summary = checked(rex.session.new_block{
              session_id = ctx.session_id, label = tool.label,
              flavor = terminal .. ".shell",
              options = { cwd = cwd_for({ block_id = live }), shell = "none", command = {
                "/bin/sh", "-c", 'while :; do "$@"; sleep 1; done', "summary",
                os.getenv("REX_WORKSPACE_SUMMARY") or "rex-summary",
                ctx.session_id, live, tool.label }, env = override_env() },
            }).block_id
            -- update_workspace saves the pair even if hiding the live side fails.
            tool.summary_id, w.dirty = summary, true
            present[summary] = "detached"
          end
          replace_block(w, live, summary)
          changed = true
        elseif not collapsed and visible == summary then
          replace_block(w, summary, live)
          changed = true
        end
      end
    end
  end
  if changed then refresh(w) end
end

-- The tool column top to bottom, each tool's height, and the index of
-- `focused`. Nil unless the visible tools exactly fill one column.
local function column_tools(window, ws, focused)
  local rects, tools, heights, selected = window_rects(window), {}, {}, nil
  for live in pairs(ws.tools) do
    local visible = visible_id(window, ws, live)
    if visible then tools[#tools + 1] = { id = live, visible = visible, rect = rects[visible] } end
  end
  table.sort(tools, function(a, b) return a.rect[2] < b.rect[2] end)
  local first, total = tools[1], 0
  for i, tool in ipairs(tools) do
    if math.abs(tool.rect[1] - first.rect[1]) > 0.001
        or math.abs(tool.rect[3] - first.rect[3]) > 0.001 then return nil end
    total = total + tool.rect[4]
    heights[i] = tool.rect[4]
    if tool.id == focused then selected = i end
  end
  if not first or math.abs(total - 1) > 0.001 then return nil end
  return tools, heights, selected
end

-- Where focus enters the tool column from outside it: the tool last left if it
-- is still open, otherwise the expanded one. Rex itself would pick the nearest
-- pane, often a one-row strip at the column's end.
local function selected_tool(window, ws)
  local tools, heights = column_tools(window, ws)
  if not tools then return nil end
  local largest = 1
  for i, tool in ipairs(tools) do
    if tool.id == ws.selected and not is_collapsed(heights[i]) then return tool.id end
    if heights[i] > heights[largest] then largest = i end
  end
  return tools[largest].id
end

local function largest_other(heights, selected)
  local largest
  for i, height in ipairs(heights) do
    if i ~= selected and (not largest or height > heights[largest]) then largest = i end
  end
  return largest
end

-- Give the tool column `tools` these `heights`, however its splits nest: a
-- tool added mid-column nests a split inside the chain. Move only the dividers
-- whose ratio changes, since Rex documents that any resize wakes every summary
-- strip, even one that moves nothing. Returns whether any moved.
local function set_heights(w, tools, heights)
  local wanted, moved = {}, false
  for i, tool in ipairs(tools) do wanted[tool.visible] = heights[i] end
  -- A node's total height and one of its blocks, if all its blocks are tools.
  local function place(node)
    if node.block_id then return wanted[node.block_id], node.block_id end
    local s = node.split
    local above, top = place(s.before)
    local below, bottom = place(s.after)
    if not (above and below and s.direction == "vertical") then return nil end
    local ratio = above / (above + below)
    if math.abs(ratio - s.ratio) > 0.000001 then
      checked(rex.session.resize_pane{
        session_id = w.ctx.session_id, direction = "vertical",
        before_block_id = top, after_block_id = bottom, ratio = ratio,
      })
      moved = true
    end
    return above + below, top
  end
  for _, layer in ipairs(w.window.layers) do place(layer.layout) end
  return moved
end

-- Focus logical tool `target`, first giving it the largest tool's accordion
-- space if it is collapsed. `w` must be synced.
local function expand(w, target)
  if not w.ws.tools[target] then error("Focus Git, Yazi or Terminal before expanding it", 0) end
  local tools, heights, selected = column_tools(w.window, w.ws, target)
  local donor = tools and largest_other(heights, selected)
  -- An already open split keeps its height. A collapsed tool takes the
  -- largest tool's accordion space; other manually opened splits stay put.
  if selected and donor and is_collapsed(heights[selected]) then
    heights[selected] = heights[selected] + heights[donor] - collapsed_tool_height
    heights[donor] = collapsed_tool_height
    set_heights(w, tools, heights)
    refresh(w)
    sync_summaries(w)
  end
  focus_visible(w, target)
  return { tool = w.ws.tools[target].label, window_id = w.window.window_id }
end

-- The visible tool labeled `name`, if any.
local function tool_named(w, name)
  for live, tool in pairs(w.ws.tools) do
    if tool.label == name and visible_id(w.window, w.ws, live) then return live end
  end
end

local function expand_tool(ctx, name, if_focused)
  local w = open_workspace(ctx)
  if not w then error("Open a coding workspace first", 0) end
  -- A strip asks for this when something focuses it, such as a click. Focus
  -- may have moved on by now, as when a key passes over the strip.
  if if_focused and not has_focus(w, ctx.block_id) then return nil end
  return update_workspace(w, function()
    sync_summaries(w)
    return expand(w, name and tool_named(w, name) or w.id)
  end)
end

local function first_block(node)
  return node.block_id or first_block(node.split.before)
end

local function snapshot(window, ws)
  local function copy(node)
    if node.block_id then return { block_id = logical_id(ws, node.block_id) } end
    return { split = { direction = node.split.direction, ratio = node.split.ratio,
      before = copy(node.split.before), after = copy(node.split.after) } }
  end
  local result = {}
  for _, layer in ipairs(window.layers) do
    result[#result + 1] = { layer_id = layer.layer_id, layout = copy(layer.layout) }
  end
  return result
end

local function signature(saved)
  local function node_key(node)
    if node.block_id then return node.block_id end
    local s = node.split
    return s.direction .. string.format("(%.17g,", s.ratio)
      .. node_key(s.before) .. "," .. node_key(s.after) .. ")"
  end
  local keys = {}
  for _, layer in ipairs(saved) do keys[#keys + 1] = layer.layer_id .. node_key(layer.layout) end
  return table.concat(keys, ";")
end

-- Swap blocks back into their saved places, then move only the dividers that
-- differ. Swaps keep every split, so the window read before them still holds
-- each divider's ratio and which of a tool's two blocks is visible.
local function restore_snapshot(w, saved)
  local ctx, window, ws = w.ctx, w.window, w.ws
  for _, target in ipairs(saved) do
    local layer
    for _, candidate in ipairs(window.layers) do
      if candidate.layer_id == target.layer_id then layer = candidate end
    end
    local current = {}
    for i, id in ipairs(layer and leaf_ids(layer.layout) or {}) do current[i] = logical_id(ws, id) end
    for index, live in ipairs(leaf_ids(target.layout)) do
      if current[index] ~= live then
        checked(rex.session.swap_blocks{ session_id = ctx.session_id,
          block_id = visible_id(window, ws, current[index]),
          other_block_id = visible_id(window, ws, live) })
        for j = index + 1, #current do
          if current[j] == live then current[j] = current[index] end
        end
        current[index] = live
      end
    end
    local function resize(node, now)
      if not node.split then return end
      local s, n = node.split, now and now.split
      if not (n and n.direction == s.direction and n.ratio == s.ratio) then
        checked(rex.session.resize_pane{
          session_id = ctx.session_id, direction = s.direction, ratio = s.ratio,
          before_block_id = visible_id(window, ws, first_block(s.before)),
          after_block_id = visible_id(window, ws, first_block(s.after)),
        })
      end
      resize(s.before, n and n.before); resize(s.after, n and n.after)
    end
    resize(target.layout, layer and layer.layout)
  end
end

-- The splits enclosing a logical block, innermost first, with its side of each.
local function enclosing_splits(window, ws, id)
  local function walk(node, path)
    if node.block_id then return logical_id(ws, node.block_id) == id end
    if not node.split then return false end
    for _, side in ipairs({ "before", "after" }) do
      if walk(node.split[side], path) then
        path[#path + 1] = { split = node.split, side = side }
        return true
      end
    end
    return false
  end
  for _, layer in ipairs(window.layers) do
    local path = {}
    if walk(layer.layout, path) then return path end
  end
  return {}
end

-- Move one divider, keeping the same divider at a limit rather than silently
-- resizing an ancestor.
local function nudge(ctx, split, delta)
  local ratio = math.max(min_ratio, math.min(max_ratio, split.ratio + delta))
  if math.abs(ratio - split.ratio) > 0.00001 then
    checked(rex.session.resize_pane{
      session_id = ctx.session_id, direction = split.direction,
      before_block_id = first_block(split.before),
      after_block_id = first_block(split.after), ratio = ratio,
    })
  end
end

local opposite = { grow = "shrink", shrink = "grow", left = "right", right = "left",
  up = "down", down = "up" }

local function edit_workspace(ctx, kind, operation, change)
  local w = open_workspace(ctx)
  if not w then return end
  return update_workspace(w, function()
    sync_summaries(w)
    local ws, focused = w.ws, w.id
    local before = snapshot(w.window, ws)
    local last = ws.history[#ws.history]
    if last and last.kind == kind and last.block_id == focused
        and last.operation == opposite[operation] and last.after == signature(before) then
      restore_snapshot(w, last.before)
      table.remove(ws.history)
      refresh(w)
    else
      -- A mouse resize, close, or new split starts a new history. Never replay a
      -- saved arrangement over an unrelated structural edit.
      if last and last.after ~= signature(before) then ws.history = {} end
      change(w, focused)
      refresh(w)
      ws.history[#ws.history + 1] = { kind = kind, operation = operation,
        block_id = focused, before = before, after = signature(snapshot(w.window, ws)) }
    end
    w.dirty = true
    sync_summaries(w)
    focus_visible(w, focused)
  end)
end

action{
  name = "workspace_resize",
  title = "Grow or shrink focused pane",
  category = "Pane",
  args = { grow = "boolean" },
  run = function(ctx, args)
    return edit_workspace(ctx, "resize", args.grow and "grow" or "shrink", function(w, focused)
      local tools, heights, selected = column_tools(w.window, w.ws, focused)
      local open = 0
      for _, height in ipairs(heights or {}) do
        if not is_collapsed(height) then open = open + 1 end
      end
      -- A strip, or a tool sharing the column with other open splits, trades
      -- height with them. A tool open alone already has the column's height,
      -- so it grows and shrinks the column's width, like any other pane.
      if selected and #tools > 1 and (open > 1 or is_collapsed(heights[selected])) then
        if args.grow then
          local remaining = math.min(resize_step, 1 - (#tools - 1) * collapsed_tool_height - heights[selected])
          local neighbors = {}
          for i = 1, #tools do if i ~= selected then neighbors[#neighbors + 1] = i end end
          table.sort(neighbors, function(a, b) return math.abs(a - selected) < math.abs(b - selected) end)
          for _, i in ipairs(neighbors) do
            local delta = math.max(0, math.min(remaining, heights[i] - collapsed_tool_height))
            heights[i], heights[selected], remaining = heights[i] - delta, heights[selected] + delta, remaining - delta
          end
        else
          local receiver = largest_other(heights, selected)
          local delta = math.max(0, math.min(resize_step, heights[selected] - collapsed_tool_height))
          heights[selected], heights[receiver] = heights[selected] - delta, heights[receiver] + delta
        end
        set_heights(w, tools, heights)
        return
      end
      -- A tool moves the column's side, never a divider inside the column.
      local parent
      for _, candidate in ipairs(enclosing_splits(w.window, w.ws, focused)) do
        if not selected or candidate.split.direction == "horizontal" then
          parent = candidate
          break
        end
      end
      if parent then
        nudge(ctx, parent.split, (args.grow and resize_step or -resize_step)
          * (parent.side == "before" and 1 or -1))
      end
    end)
  end,
}

action{
  name = "workspace_resize_height",
  title = "Move horizontal divider reversibly",
  category = "Pane",
  args = { direction = "string" },
  run = function(ctx, args)
    if args.direction ~= "up" and args.direction ~= "down" then error("Use up or down", 0) end
    return edit_workspace(ctx, "height", args.direction, function(w, focused)
      local tools, heights, selected = column_tools(w.window, w.ws, focused)
      if selected and #tools > 1 then
        local before = selected > 1 and selected - 1 or 1
        local donor = args.direction == "up" and before or before + 1
        local receiver = args.direction == "up" and before + 1 or before
        local delta = math.max(0, math.min(resize_step, heights[donor] - collapsed_tool_height))
        heights[donor], heights[receiver] = heights[donor] - delta, heights[receiver] + delta
        set_heights(w, tools, heights)
        return
      end
      for _, parent in ipairs(enclosing_splits(w.window, w.ws, focused)) do
        if parent.split.direction == "vertical" then
          return nudge(ctx, parent.split, args.direction == "up" and -resize_step or resize_step)
        end
      end
    end)
  end,
}

action{
  name = "workspace_move",
  title = "Move pane reversibly",
  category = "Pane",
  args = { direction = "string" },
  run = function(ctx, args)
    if not opposite[args.direction] then error("Use left, right, up or down", 0) end
    return edit_workspace(ctx, "move", args.direction, function(w, focused)
      -- Rex finds the neighbor; focus then returns to the moving pane.
      focus_visible(w, focused)
      checked(rex.session.focus_direction{ session_id = ctx.session_id, direction = args.direction })
      refresh(w)
      local source, target = visible_id(w.window, w.ws, focused), w.window.focused_block_id
      focus_visible(w, focused)
      if target ~= source then
        checked(rex.session.swap_blocks{ session_id = ctx.session_id,
          block_id = source, other_block_id = target })
      end
    end)
  end,
}

action{
  name = "workspace_close",
  title = "Close workspace pane",
  category = "Pane",
  run = function(ctx)
    local w = open_workspace(ctx)
    if not w then return end
    return update_workspace(w, function()
      local id, ws = w.id, w.ws
      local tool = ws.tools[id]
      local focused = logical_id(ws, w.window.focused_block_id) == id
      checked(rex.call("block.close", { session_id = ctx.session_id, block_id = id }))
      if tool and tool.summary_id then
        rex.call("block.close", { session_id = ctx.session_id, block_id = tool.summary_id })
      end
      ws.tools[id], ws.history, w.dirty = nil, {}, true
      -- The block beside a closed tool takes its space. Show the program of a
      -- strip that grows now, not at the next key, and keep focus in the column.
      if tool and refresh(w) then
        sync_summaries(w)
        local next_tool = focused and selected_tool(w.window, ws)
        if next_tool then focus_visible(w, next_tool) end
      end
    end)
  end,
}

-- The first free "Terminal N" label, numbering from 2 after the original.
local function new_tool_label(ws)
  local used = {}
  for _, tool in pairs(ws.tools) do used[tool.label] = true end
  local n = 2
  while used["Terminal " .. n] do n = n + 1 end
  return "Terminal " .. n
end

-- With focus in the tool accordion, a new terminal joins it below the focused
-- tool. Like a strip that expands, it takes the largest tool's space and that
-- tool collapses. Anywhere else the app splits the focused pane as usual.
action{
  name = "workspace_new_pane",
  title = "New pane; in the tool accordion, a new tool",
  category = "Pane",
  run = function(ctx)
    local w = open_workspace(ctx)
    local added = w and w.ws.tools[w.id] and update_workspace(w, function()
      sync_summaries(w)
      local tools, heights, selected = column_tools(w.window, w.ws, w.id)
      if not (selected and #tools > 1) then return nil end
      local donor = selected
      for i, height in ipairs(heights) do
        if height > heights[donor] + 0.000001 then donor = i end
      end
      local final = {}
      for i, height in ipairs(heights) do
        final[#final + 1] = i == donor and collapsed_tool_height or height
        if i == selected then final[#final + 1] = heights[donor] - collapsed_tool_height end
      end
      local label = new_tool_label(w.ws)
      local id = checked(rex.session.new_block{
        session_id = ctx.session_id, label = label, flavor = terminal .. ".shell",
        options = { cwd = cwd_for({ block_id = w.id }) },
      }).block_id
      w.ws.tools[id], w.blocks[id], w.dirty = { label = label }, "detached", true
      -- When the focused tool is the largest, as when it is expanded, this
      -- split alone gives both their final heights.
      checked(rex.session.move_block{
        session_id = ctx.session_id, block_id = id, anchor_block_id = tools[selected].visible,
        direction = "vertical", side = "after",
        ratio = donor == selected and collapsed_tool_height / heights[selected] or 0.5,
      })
      w.blocks[id], w.ws.history = "placed", {}
      refresh(w)
      local column = column_tools(w.window, w.ws)
      if column and set_heights(w, column, final) then refresh(w) end
      sync_summaries(w)
      focus_visible(w, id)
      return { tool = label, block_id = id }
    end)
    if added then return added end
    rex.client.queue("pane.split.auto")
  end,
}

-- Cycle arrangements while keeping terminal processes and focus alive.
action{
  name = "workspace_next_layout",
  title = "Next pane layout: columns / rows / main and stack",
  category = "Pane",
  run = function(ctx)
    local w = open_workspace(ctx)
    if not w then return end
    return update_workspace(w, function()
      sync_summaries(w)
      local ws, result = w.ws, nil
      for _, layer in ipairs(w.window.layers) do
        if layer.kind == "tiled" then
          -- Layout cycling gives every tool a normal-sized pane again, so it
          -- places live programs where their summaries showed.
          local ids = {}
          each_leaf(layer.layout, function(leaf) ids[#ids + 1] = logical_id(ws, leaf.block_id) end)
          if #ids < 2 then break end
          local mode = (ws.layout_cycle or 0) % 3 + 1
          local first = visible_id(w.window, ws, ids[1])
          if first ~= ids[1] then replace_block(w, first, ids[1]) end
          for i = 2, #ids do
            local id = visible_id(w.window, ws, ids[i])
            checked(rex.session.detach_block{ session_id = ctx.session_id, block_id = id })
            w.blocks[id] = "detached"
          end
          for i = 2, #ids do
            local direction = mode == 1 and "horizontal" or "vertical"
            local ratio = 1 / (#ids - i + 2)
            if mode == 3 and i == 2 then direction, ratio = "horizontal", 0.55 end
            checked(rex.session.move_block{
              session_id = ctx.session_id, block_id = ids[i], anchor_block_id = ids[i - 1],
              direction = direction, side = "after", ratio = ratio,
            })
            w.blocks[ids[i]] = "placed"
          end
          ws.layout_cycle, ws.history, w.dirty = mode, {}, true
          refresh(w)
          sync_summaries(w)
          result = { layout = ({ "columns", "rows", "main and stack" })[mode] }
          break
        end
      end
      focus_visible(w, w.id)
      return result
    end)
  end,
}

action{
  name = "workspace_focus",
  title = "Move workspace focus",
  category = "Development",
  args = { direction = "string" },
  run = function(ctx, args)
    local function move()
      checked(rex.session.focus_direction{ session_id = ctx.session_id, direction = args.direction })
    end
    local w = open_workspace(ctx)
    if not w then return move() end
    return update_workspace(w, function()
      local ws, source = w.ws, w.id
      -- Remember the tool being left, so focus can come back to it.
      if ws.tools[source] and ws.selected ~= source then
        ws.selected, w.dirty = source, true
      end
      -- Up and down the tool column the next tool is known. Focusing it
      -- directly saves landing on a strip that is about to be replaced.
      local tools, _, index = column_tools(w.window, ws, source)
      local step = ({ up = -1, down = 1 })[args.direction]
      local neighbor = index and step and tools[index + step]
      if neighbor then
        sync_summaries(w)
        return expand(w, neighbor.id)
      end
      -- Start at this client's pane even when another client changed server
      -- focus. A queued key can still name the live terminal or summary that
      -- the last key detached. Resolve its visible partner before focusing it.
      if ctx.block_id then focus_visible(w, source) end
      move()
      refresh(w)
      local block, layer = find_block(w.window, w.window.focused_block_id)
      local target = block and layer.kind == "tiled" and logical_id(ws, block.block_id)
      if target and ws.tools[target] then
        if source and not ws.tools[source] then
          target = selected_tool(w.window, ws) or target
        end
        sync_summaries(w)
        return expand(w, target)
      end
    end)
  end,
}

-- A focused floating pane over `window`, the size of `bounds`.
local function floating(ctx, window, bounds, label, command)
  return checked(rex.session.new_layer{
    session_id = ctx.session_id, window_id = window and window.window_id,
    bounds = bounds, focus = true, layout = pane(label, cwd_for(ctx), command),
  })
end

local function session_picker()
  return os.getenv("REX_SESSION_PICKER") or "session-picker"
end

local function remember_project(cwd)
  -- A history-write failure must not block opening a project.
  rex.exec({ session_picker(), "--record", cwd })
end

local function project_title(cwd)
  local remote = rex.exec({ "git", "-C", cwd, "remote", "get-url", "origin" })
  if remote and remote.ok then
    local url = remote.stdout:gsub("%s+$", ""):gsub("/+$", ""):gsub("%.git$", "")
    local path = url:match("^%a[%w+.-]*://[^/]+/(.+)$") or url:match("^[^/]+:(.+)$")
    local title = path and path:match("([^/]+/[^/]+)$")
    if title then return title end
  end
  return cwd:match("([^/]+)/?$") or cwd
end

action{
  name = "code_layout",
  title = "Coding workspace: Claude, Codex / Cursor, Git, Yazi, terminal",
  category = "Development",
  args = { cwd = "string?", client_id = "string?" },
  run = function(ctx, args)
    local cwd = cwd_for(ctx, args)
    -- Use the same directory policy as the agent wrappers.
    local work = checked(rex.exec({ "work-dir", cwd }))
    local second = work.ok and "Cursor" or "Codex"
    local command = work.ok
      and { "cursor-agent", "--model", "gemini-4-neon[context=1m,reasoning_effort=xhigh]" }
      or { "codex" }
    local result = checked(rex.session.new_window{
      session_id = ctx.session_id,
      window_label = project_title(cwd),
      -- Start with Git expanded and the other tools as small labeled strips.
      layout = rex.layout.horizontal(0.55,
        rex.layout.vertical(0.5,
          pane("Claude", cwd, { "claude" }),
          pane(second, cwd, command)),
        rex.layout.vertical(expanded_tool_height,
          pane("Git", cwd, { "lazygit" }),
          rex.layout.vertical(0.5,
            pane("Yazi", cwd, { "yazi" }),
            pane("Terminal", cwd)))),
    })
    local w = open_workspace({ session_id = ctx.session_id, block_id = result.block_ids[1] })
    update_workspace(w, function()
      sync_summaries(w)
      expand(w, tool_named(w, "Git"))
      w.ws.project, w.dirty = cwd, true
    end)
    remember_project(cwd)
    if ctx.client_id and args.client_id ~= "" then
      rex.client.queue("client.tab.goto", { index = -1 })
    end
    return result
  end,
}

action{
  name = "code_project_open",
  title = "Open or return to a coding project",
  category = "Development",
  args = { cwd = "string", client_id = "string?" },
  run = function(ctx, args)
    local cwd = cwd_for(ctx, args)
    local view = checked(rex.session.view{})
    local state = load_workspace_state(view.session_id)
    for index, window in ipairs(view.windows) do
      local ws = state.windows[window.window_id]
      if ws and ws.project == cwd then
        checked(rex.session.focus_window{ session_id = ctx.session_id, window_id = window.window_id })
        if args.client_id and args.client_id ~= "" then
          rex.client.queue("client.tab.goto", { index = index })
        end
        remember_project(cwd)
        return { window_id = window.window_id }
      end
    end
    return checked(rex.invoke("code_layout", { cwd = cwd, client_id = args.client_id or "" }))
  end,
}

action{
  name = "code_project",
  title = "Project picker: recent projects / clone from GitHub…",
  category = "Development",
  run = function(ctx)
    local window = window_for(ctx)
    -- Shell launchers act through a CLI connection. Retain the app that owns
    -- their pane; the Windows preview can have multiple app connections.
    local apps = {}
    for _, client in ipairs(checked(rex.session.list_clients{}).clients) do
      if client.info and client.info.kind == "app" then apps[client.client_id] = true end
    end
    local block = window and find_block(window, ctx.block_id)
    local owner = block and block.owner
    local client_id = apps[ctx.client_id] and ctx.client_id or (owner and apps[owner] and owner) or ""
    return floating(ctx, window, { 0.12, 0.12, 0.76, 0.76 }, "Projects", { "bash", "-c", [[
"$1" "$2" "$3"
status=$?
if [ "$status" -ne 0 ]; then
  printf '\nPicker failed (exit %s). Press Enter to close.\n' "$status"
  read -r
fi
]], "rex-project-picker", session_picker(), ctx.session_id, client_id })
  end,
}

action{
  name = "terminal_tab",
  title = "New terminal tab in current directory",
  category = "Development",
  args = { cwd = "string?" },
  run = function(ctx, args) return new_window(ctx, args, "Terminal") end,
}

action{
  name = "code_tool_expand",
  title = "Tools: Expand focused right-hand tool",
  category = "Development",
  args = { if_focused = "boolean?" },
  run = function(ctx, args) return expand_tool(ctx, nil, args and args.if_focused) end,
}
for _, tool in ipairs(tool_labels) do
  action{
    name = "code_tool_" .. tool:lower(),
    title = "Tools: Expand " .. tool,
    category = "Development",
    run = function(ctx) return expand_tool(ctx, tool) end,
  }
end

-- These appear alongside Rex's native commands in its searchable palette.
local commands = {
  { "run_claude", "Claude Code", { "claude" } },
  { "run_codex", "Codex", { "codex" } },
  { "run_cursor", "Cursor", { "cursor-agent" } },
  { "run_agy", "Antigravity", { "agy" } },
  { "run_grok", "Grok", { "grok" } },
  { "run_git", "Git (lazygit)", { "lazygit" } },
  { "run_yazi", "Files (Yazi)", { "yazi" } },
  { "run_helix", "Editor (Helix)", { "hx" } },
  { "run_gcloud_switch", "GCP: Switch project", { "gcloud-switch" } },
  { "run_gcloud_reauth", "GCP: Re-authenticate", { "gcloud-reauth" } },
}
for _, entry in ipairs(commands) do
  local name, title, command = entry[1], entry[2], entry[3]
  action{
    name = name,
    title = title,
    category = "Development",
    run = function(ctx) return new_window(ctx, nil, title, command) end,
  }
end

-- These run on the session's server, including when invoked by the Windows
-- forwarding loader. A normal terminal tab provides progress and sudo input.
for _, entry in ipairs({
  { "update", "Update system" },
  { "rebuild", "Rebuild system" },
}) do
  local kind, title = entry[1], entry[2]
  action{
    name = "system_" .. kind,
    title = title,
    category = "System",
    run = function(ctx)
      local dotfiles = os.getenv("HOME") .. "/src/github.com/tteggel/.dotfiles"
      return new_window(ctx, { cwd = dotfiles }, title,
        { "bash", "-c", [[
bash "$1"
status=$?
printf '\nCommand finished (exit %s). Press Enter to close this tab.\n' "$status"
read -r
]], "rex-system-" .. kind, dotfiles .. "/scripts/" .. kind .. "-system.sh" })
    end,
  }
end

-- Appearance settings are client-owned. Apply once from the command palette;
-- keeping them in an action avoids resetting a client's choices on reload.
action{
  name = "workspace_appearance",
  title = "Apply workspace appearance",
  category = "Appearance",
  run = function()
    local function set(key, value) rex.client.queue("client.setting." .. key, { value = value }) end
    -- Summary swaps briefly add/remove panes. Client auto-balancing races the
    -- explicit accordion heights and turns the strips back into normal splits.
    set("autobalance_splits", false)
    set("pane_style", "compact")
    set("titlebar_mode", "compact")
    set("show_window_controls", false)
    set("pane_header_visibility", "never")
    for _, button in ipairs({ "split_right", "split_down", "float", "maximize", "minimize", "close" }) do
      set("pane_buttons." .. button, false)
    end
    -- Rex's dim fades only the text of inactive panes, never their background,
    -- so an accent edge marks the active pane instead.
    set("inactive_pane_dim_amount", 0.6)
    set("highlight_active_pane_edges", true)
    set("active_pane_highlight_opacity", 0.6)
    set("copy_on_select", true)
    set("font_family", "ZedMono NF")
    set("font_size", 11)
  end,
}

-- Ctrl+Shift controls the workspace; Ctrl remains available to terminal apps.
action{
  name = "workspace_lock",
  title = "Lock workspace keys",
  category = "Pane",
  run = function()
    -- Leave scroll mode before locking workspace keys.
    rex.client.queue("pane.copy_mode.exit")
    rex.client.queue("client.mode.enter", { name = "locked" })
  end,
}
rex.mode("locked", { exclusive = false })
rex.bind("locked/ctrl+shift+g", "client.mode.exit_all")
rex.bind("locked/escape", "pane.send_key", { key = "escape" })
-- The Windows preview's other built-in shortcuts must also pass through when
-- locked. Nonexclusive mode lets ordinary typing reach the terminal as usual.
local client_shortcuts = {
  "ctrl+,", "f1", "f6", "ctrl+shift+,", "ctrl+k", "ctrl+g", "ctrl+p",
  "ctrl+shift+f", "ctrl+tab", "ctrl+shift+tab", "ctrl+shift+pageup", "ctrl+shift+pagedown",
  "ctrl+shift+6", "ctrl+shift+7", "ctrl+shift+8", "ctrl+shift+9", "ctrl+d", "ctrl+shift+d",
  "ctrl+alt+enter", "ctrl+alt+m", "ctrl+alt+shift+enter", "ctrl+]", "ctrl+[",
  "ctrl+alt+shift+left", "ctrl+alt+shift+right", "ctrl+shift+c", "ctrl+c", "ctrl+shift+v",
  "ctrl+v", "shift+insert", "ctrl+shift+a", "shift+pageup", "ctrl+pageup",
  "shift+pagedown", "ctrl+pagedown", "ctrl+home", "ctrl+end", "ctrl+f", "f3", "shift+f3",
  "ctrl+shift+i", "ctrl+insert", "ctrl+shift+insert", "ctrl+shift+m", "ctrl+n", "f11",
  "alt+enter", "ctrl+/", "ctrl+.", "ctrl+=", "ctrl+-", "ctrl+0", "ctrl+alt+t",
}
for _, key in ipairs(client_shortcuts) do
  rex.bind("locked/" .. key, "pane.send_key", { key = key })
end
-- Keep ordinary shell/editor controls available to terminal applications.
for _, key in ipairs({ "ctrl+d", "ctrl+g", "ctrl+k", "ctrl+n", "ctrl+p", "ctrl+f", "ctrl+[", "ctrl+]" }) do
  rex.bind(key, "pane.send_key", { key = key })
end
-- Every workspace key, in the order Ctrl+Shift+/ lists them, so the help
-- cannot drift from the bindings. A string starts a help section, and a row
-- without help joins the help line above it. Rows with a label instead of a
-- key describe keys Rex already handles. copy/ keys apply in scroll mode.
local bindings = {
  "Workspace",
  { "ctrl+shift+g", "workspace_lock", help = "Lock / unlock workspace keys" },
  { "ctrl+shift+q", "client.host.disconnect", help = "Disconnect host; keep sessions running" },
  { "ctrl+shift+p", "client.palette.toggle", help = "Command palette" },
  { "ctrl+shift+b", "client.sidebar.toggle", help = "Show / hide tab sidebar" },
  { "ctrl+shift+/", "workspace_help", help = "This help" },
  "Panes",
  { "ctrl+shift+n", "workspace_new_pane", help = "New / close pane" },
  { "ctrl+shift+w", "workspace_close" },
  { "ctrl+shift+h", "workspace_focus", { direction = "left" },
    help = "Focus left / down / up / right; expand tools" },
  { "ctrl+shift+j", "workspace_focus", { direction = "down" } },
  { "ctrl+shift+k", "workspace_focus", { direction = "up" } },
  { "ctrl+shift+l", "workspace_focus", { direction = "right" } },
  { "ctrl+alt+shift+h", "workspace_move", { direction = "left" },
    help = "Swap pane; opposite steps restore positions" },
  { "ctrl+alt+shift+j", "workspace_move", { direction = "down" } },
  { "ctrl+alt+shift+k", "workspace_move", { direction = "up" } },
  { "ctrl+alt+shift+l", "workspace_move", { direction = "right" } },
  { "ctrl+shift+=", "workspace_resize", { grow = true },
    help = "Grow / shrink; opposite steps restore sizes" },
  { "ctrl+shift+-", "workspace_resize", { grow = false } },
  { "ctrl+shift+z", "pane.zoom", help = "Toggle pane zoom" },
  { "ctrl+shift+space", "workspace_next_layout", help = "Cycle columns / rows / main and stack" },
  "Tabs and projects",
  { "ctrl+shift+t", "terminal_tab", help = "Plain terminal tab in current directory" },
  { "ctrl+alt+shift+t", "code_layout", help = "Coding workspace in current directory" },
  { "ctrl+shift+1", "client.tab.goto", { index = 1 }, help = "Go to tab 1..5" },
  { "ctrl+shift+2", "client.tab.goto", { index = 2 } },
  { "ctrl+shift+3", "client.tab.goto", { index = 3 } },
  { "ctrl+shift+4", "client.tab.goto", { index = 4 } },
  { "ctrl+shift+5", "client.tab.goto", { index = 5 } },
  { "ctrl+shift+[", "client.tab.previous", help = "Previous / next tab" },
  { "ctrl+shift+]", "client.tab.next" },
  { "ctrl+shift+o", "code_project", help = "Project picker" },
  "Coding tools",
  { "ctrl+alt+shift+1", "code_tool_git", help = "Expand Git / Yazi / Terminal" },
  { "ctrl+alt+shift+2", "code_tool_yazi" },
  { "ctrl+alt+shift+3", "code_tool_terminal" },
  { "ctrl+shift+enter", "code_tool_expand", help = "Expand focused tool" },
  { "ctrl+alt+shift+up", "workspace_resize_height", { direction = "up" },
    help = "Move horizontal divider" },
  { "ctrl+alt+shift+down", "workspace_resize_height", { direction = "down" } },
  "Scroll mode",
  { "ctrl+shift+s", "pane.copy_mode.enter", help = "Enter / leave scroll mode" },
  { "copy/ctrl+shift+s", "pane.copy_mode.exit" },
  { "copy/j", "pane.copy_mode.move", { to = "scroll_down" }, help = "Scroll down / up one line" },
  { "copy/down", "pane.copy_mode.move", { to = "scroll_down" } },
  { "copy/k", "pane.copy_mode.move", { to = "scroll_up" } },
  { "copy/up", "pane.copy_mode.move", { to = "scroll_up" } },
  { "copy/d", "pane.copy_mode.move", { to = "half_page_down" }, help = "Half page down / up" },
  { "copy/u", "pane.copy_mode.move", { to = "half_page_up" } },
  { label = "/, Enter, n / Shift+N", help = "Search, confirm, next / previous match" },
  { label = "Esc", help = "Cancel search / leave scroll mode" },
}
local help_notes = {
  "Collapsed tools show directory and Git summaries; their programs keep running.",
  "Growing a strip opens a split; moving focus keeps other open splits.",
  "A tool open alone grows / shrinks the tool column's width.",
  "New panes opened from the tools join them, below the focused tool.",
  "Project picker: Ctrl+G GitHub, Ctrl+N local, Ctrl+U remote, Ctrl+R sessions.",
  "Existing projects reuse their tab; coding tabs show org/repo.",
}

-- The Windows preview can stop dispatching custom action shortcuts while the
-- same actions still work in its palette. Use the key-forwarding path for
-- navigation, so the server executes it directly for the focused pane.
local forwarded = {
  workspace_focus = true, workspace_resize = true, workspace_resize_height = true,
  workspace_move = true, workspace_close = true, code_project = true,
}
for _, binding in ipairs(bindings) do
  local key, name, args = binding[1], binding[2], binding[3]
  if type(binding) == "table" and name then
    if forwarded[name] or name:match("^code_tool_") then
      rex.bind(key, function()
        local _, err = rex.invoke(name, args)
        if err then error(err, 0) end
        return true
      end)
    else
      rex.bind(key, name, args)
    end
    -- Locked mode hands workspace keys to the terminal, except the unlock key.
    if not key:match("^%a+/") and key ~= "ctrl+shift+g" then
      rex.bind("locked/" .. key, "pane.send_key", { key = key })
    end
  end
end

-- "ctrl+alt+shift+h" -> "Ctrl+Alt+Shift+H"; a bare scroll-mode "j" stays "j".
local function key_label(key)
  key = key:gsub("^%a+/", "")
  local modified = key:find("+", 1, true) ~= nil
  return (key:gsub("[^+]+", function(part)
    if #part > 1 or modified then return part:sub(1, 1):upper() .. part:sub(2) end
  end))
end

-- Keys sharing their modifiers collapse: "Ctrl+Shift+H/J/K/L".
local function keys_label(keys)
  local labels, suffixes, seen = {}, {}, {}
  for _, key in ipairs(keys) do
    local label = key_label(key)
    if not seen[label] then labels[#labels + 1], seen[label] = label, true end
  end
  local prefix = labels[1]:match("^(.*%+)")
  for i, label in ipairs(labels) do
    local rest = prefix and label:sub(1, #prefix) == prefix and label:sub(#prefix + 1)
    if not rest or rest:find("+", 1, true) then return table.concat(labels, ", ") end
    suffixes[i] = rest
  end
  return prefix .. table.concat(suffixes, "/")
end

local function help_text()
  local bold, cyan, dim, reset = "\27[1m", "\27[36m", "\27[2m", "\27[0m"
  local rows, width = {}, 0
  for _, binding in ipairs(bindings) do
    local last = rows[#rows]
    if type(binding) == "string" then
      rows[#rows + 1] = { section = binding }
    elseif binding.help then
      rows[#rows + 1] = { label = binding.label, keys = { binding[1] }, help = binding.help }
    elseif last and last.keys then
      last.keys[#last.keys + 1] = binding[1]
    end
  end
  for _, row in ipairs(rows) do
    if row.help then
      row.label = row.label or keys_label(row.keys)
      width = math.max(width, #row.label)
    end
  end
  local lines = { bold .. cyan .. "═══ Rex workspace bindings ═══" .. reset }
  for _, row in ipairs(rows) do
    if row.section then
      lines[#lines + 1] = "\n" .. bold .. row.section .. reset
    else
      lines[#lines + 1] = "  " .. row.label .. string.rep(" ", width - #row.label + 3) .. row.help
    end
  end
  lines[#lines + 1] = ""
  for _, note in ipairs(help_notes) do lines[#lines + 1] = "  " .. note end
  lines[#lines + 1] = "\n" .. dim .. "Press any key to close." .. reset
  return table.concat(lines, "\n")
end

action{
  name = "workspace_help",
  title = "Workspace keybindings help",
  category = "Development",
  run = function(ctx)
    return floating(ctx, window_for(ctx), { 0.12, 0.08, 0.76, 0.84 }, "Rex keybindings",
      { "bash", "-c", [[printf '%s' "$1"; read -rsn1 _]], "rex-keybindings", help_text() })
  end,
}
