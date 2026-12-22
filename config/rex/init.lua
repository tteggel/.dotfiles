-- The WSL server runs these actions; Windows can register forwarding wrappers.
-- Inspect the connected build with `rex -C THOMBC actions --json`.
local action = ... or rex.action
local terminal = "com.superlogical.terminal"
local filesystem = "com.superlogical.fs"
-- A collapsed tool is a headerless strip one text row tall. A row's share of
-- the window depends on the screen, so each window records the height its
-- strips were fitted to (workspace_fit); until the first fit, this one.
local default_strip_height = 0.015
-- Each keyboard resize moves a divider this far, within these ratio limits.
local resize_step = 0.05
local min_ratio, max_ratio = 0.04, 0.96
local tool_labels = { "Git", "Files", "zsh" }

-- Whether a member of workspace w this tall is a strip.
local function is_collapsed(w, height)
  return height <= w.strip + 0.000001
end

local function checked(result, err)
  if result == nil then error(err or "Rex request failed", 0) end
  return result
end

local function cwd_for(ctx, args, fallback)
  local cwd = args and args.cwd
  local home = os.getenv("HOME")
  if not cwd and ctx.block_id then
    local process = rex.block.call(terminal, "process", { block_id = ctx.block_id })
    cwd = process and ((process.foreground and process.foreground.cwd)
      or (process.child and process.child.cwd))
    home = process and process.home or home
    if not process then
      local location = rex.block.call(filesystem, "pwd", { block_id = ctx.block_id })
      cwd = location and location.pwd
      if cwd and cwd:sub(1, 7) == "file://" then
        cwd = cwd:match("^file://[^/]*(/.*)$")
        cwd = cwd and cwd:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
      end
    end
  end
  if not cwd or cwd == "" or cwd == "~" then cwd = fallback or home end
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

local function file_pane(cwd)
  return { block = { flavor = filesystem .. ".browser", label = "Files",
    options = { working_dir = cwd } } }
end

local function new_window(ctx, label, layout)
  local result = checked(rex.session.new_window{
    session_id = ctx.session_id,
    window_label = label,
    layout = layout,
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
  for live, tool in pairs(ws.members) do
    if tool.summary_id == id then return live end
  end
  return id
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
-- `state`, whether the session had `saved` any, `id`, the logical ID of the
-- pane the action targets, and `strip`, the height of its strips. Nil
-- outside any window.
-- Set `dirty` after changing `ws`, and refresh after changing the layout.
-- The first sync fetches `blocks`, each block's placement by ID, and whatever
-- then adds, closes, places or detaches a block records it there, so an action
-- asks Rex once. Another client's changes meanwhile wait for the next action.
local function open_workspace(ctx)
  local window, view = window_for(ctx)
  if not window then return nil end
  local state, saved = load_workspace_state(view.session_id)
  local ws = state.windows[window.window_id] or { members = {}, history = {} }
  state.windows[window.window_id] = ws
  return { ctx = ctx, view = view, window = window, ws = ws, state = state, saved = saved,
    id = logical_id(ws, ctx.block_id or window.focused_block_id),
    strip = ws.strip or default_strip_height }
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
  local tool = ws.members[id]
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

-- Close a block without waiting for it, and forget it.
local function close_block(w, id)
  rex.call("block.close", { session_id = w.ctx.session_id, block_id = id })
  if w.blocks then w.blocks[id] = nil end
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
  for live, tool in pairs(ws.members) do
    local summary = tool.summary_id
    if not present[live] or (summary and not present[summary]) then
      -- Closing a visible summary closes its hidden terminal as well. The
      -- renderer handles mouse closes; this also reconciles reloads and races.
      if present[live] == "detached" then close_block(w, live) end
      if summary and present[summary] then close_block(w, summary) end
      ws.members[live], w.dirty, changed = nil, true, true
    else
      local visible = rects[live] and live or summary
      local rect = visible and rects[visible]
      if rect then
        local collapsed = is_collapsed(w, rect[4])
        if collapsed and visible == live then
          if not summary then
            -- A summary that exits starts again, so its strip only goes when
            -- something closes it. Closing it hangs up the loop, and the
            -- summary closes the tool it hid (above, if that fails); a crash
            -- must not look like that and take the user's hidden program.
            -- rex-summary (home/rex.nix) runs config/rex/summary.py in that
            -- loop, and is the strip's own program so that the rex_summary
            -- resume rule (below) brings the strip back after a restart. The
            -- tests set REX_WORKSPACE_SUMMARY to their checkout's copy, which
            -- loops here instead, whatever rex-summary is installed.
            local command = { "rex-summary" }
            local test_summary = os.getenv("REX_WORKSPACE_SUMMARY")
            if test_summary then
              command = { "/bin/sh", "-c", 'while :; do "$@"; sleep 1; done', "summary", test_summary }
            end
            for _, arg in ipairs({ ctx.session_id, live, tool.label }) do command[#command + 1] = arg end
            summary = checked(rex.session.new_block{
              session_id = ctx.session_id, label = tool.label,
              flavor = terminal .. ".shell",
              options = { cwd = cwd_for({ block_id = live }, nil, ws.project), shell = "none",
                command = command, env = override_env() },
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

-- The workspace model. Rex divides a space in two; read as a tree, a chain of
-- same-direction splits is one row or column of any number of children. Each
-- accordion member (ws.members) records its accordion's ID, and an accordion
-- is a run of its members next to each other in a column, so two accordions
-- can share a column. A member anywhere else is an accordion of its own.
-- Only membership is stored: the rest is read from Rex each time, so mouse
-- resizes and Rex's own splits cannot put the model out of step. Accordions
-- are vertical for now; a run in a row would be a horizontal one.
-- describe() writes the model as the tests compare it.

-- The window's tiled layout. A leaf has the logical `id` (a summary reads as
-- its tool), the `visible` block's ID and its `rect`. A container has `kind`,
-- "row" or "col", its `children`, a `rect` around them, and the Rex `splits`
-- dividing it, each between children first..mid and mid + 1..last.
local function read_layout(window, ws)
  local function read(node)
    if node.block_id then
      return { id = logical_id(ws, node.block_id), visible = node.block_id, rect = node.rect }
    end
    local container = { kind = node.split.direction == "horizontal" and "row" or "col",
      children = {}, splits = {} }
    local function add(part)
      if part.split and part.split.direction == node.split.direction then
        local first = #container.children + 1
        add(part.split.before)
        local mid = #container.children
        add(part.split.after)
        container.splits[#container.splits + 1] =
          { split = part.split, first = first, mid = mid, last = #container.children }
      else
        container.children[#container.children + 1] = read(part)
      end
    end
    add(node)
    local a, b = container.children[1].rect, container.children[#container.children].rect
    container.rect = { a[1], a[2], b[1] + b[3] - a[1], b[2] + b[4] - a[2] }
    return container
  end
  for _, layer in ipairs(window.layers) do
    if layer.kind == "tiled" and layer.layout then return read(layer.layout) end
  end
end

local function first_block(node)
  return node.block_id or first_block(node.split.before)
end

local function sum(list, from, to)
  local total = 0
  for i = from or 1, to or #list do total = total + list[i] end
  return total
end

-- Give a container's children these sizes along its axis. Move only the
-- dividers whose ratio changes, since Rex documents that any resize wakes
-- every summary strip, even one that moves nothing. Returns whether any moved.
local function set_sizes(w, container, sizes)
  local moved = false
  for _, s in ipairs(container.splits) do
    local ratio = sum(sizes, s.first, s.mid) / sum(sizes, s.first, s.last)
    if math.abs(ratio - s.split.ratio) > 0.000001 then
      checked(rex.session.resize_pane{
        session_id = w.ctx.session_id, direction = s.split.direction, ratio = ratio,
        before_block_id = first_block(s.split.before),
        after_block_id = first_block(s.split.after),
      })
      moved = true
    end
  end
  return moved
end

-- The accordions among a container's children, each the child indexes of a
-- run of one accordion's members. Only a column holds runs of more than one.
local function member_runs(node, ws)
  local runs, run, acc = {}, nil, nil
  for i, child in ipairs(node.children) do
    local member = child.id and ws.members[child.id]
    if member and run and node.kind == "col" and member.acc == acc then
      run[#run + 1] = i
    elseif member then
      run, acc = { i }, member.acc
      runs[#runs + 1] = run
    else
      run = nil
    end
  end
  return runs
end

-- The accordion holding logical block `id`: its ID `acc`, the layout `tree`
-- it was found in, its column `col`, the child indexes `first`..`last` of its
-- run, its `members` top to bottom, their `heights`, and `index`, the
-- position of `id`. Nil if `id` is in none.
local function accordion(w, id)
  local tree = w.ws.members[id] and read_layout(w.window, w.ws)
  if not tree then return nil end
  local function found(node, run, index)
    local members, heights = {}, {}
    for k, j in ipairs(run) do
      members[k], heights[k] = node.children[j], node.children[j].rect[4]
    end
    -- A member outside any column has one of its own, with no divider.
    local col, first = node, run[1]
    if node.kind ~= "col" then col, first = { kind = "col", children = { members[1] }, splits = {} }, 1 end
    return { acc = w.ws.members[id].acc, tree = tree, col = col, first = first,
      last = first + #run - 1, members = members, heights = heights, index = index }
  end
  local function find(node)
    for _, run in ipairs(member_runs(node, w.ws)) do
      for index, i in ipairs(run) do
        if node.children[i].id == id then return found(node, run, index) end
      end
    end
    for _, child in ipairs(node.children) do
      local a = child.kind and find(child)
      if a then return a end
    end
  end
  -- The whole layout can be one block.
  return find({ children = { tree } })
end

-- A new accordion's ID.
local function new_accordion(w)
  w.ws.last_accordion, w.dirty = (w.ws.last_accordion or 0) + 1, true
  return w.ws.last_accordion
end

-- Give accordion `a`'s members these heights. The rest of its column keeps
-- its own. Returns whether any divider moved.
local function set_heights(w, a, heights)
  local sizes = {}
  for i, child in ipairs(a.col.children) do
    sizes[i] = (i >= a.first and i <= a.last) and heights[i - a.first + 1] or child.rect[4]
  end
  return set_sizes(w, a.col, sizes)
end

-- Give `a`'s members these heights, then show programs and strips to match.
local function apply_heights(w, a, heights)
  if set_heights(w, a, heights) then refresh(w) end
  sync_summaries(w)
end

-- The model in the tests' notation, such as
--   (row (col Claude Codex) (acc Git* Files zsh))
-- where * marks an open member, not collapsed to a strip. A column that is
-- all one accordion is written as just the accordion, and the wrapper
-- around the layout as its one child.
local function describe(w)
  local labels = {}
  for _, layer in ipairs(w.window.layers) do
    for _, block in ipairs(layer.blocks) do labels[block.block_id] = block.label end
  end
  local function name(leaf)
    local label = labels[leaf.visible] or leaf.visible
    return label:find("[%s()\"]") and string.format("%q", label) or label
  end
  local function write(node)
    local runs, run_at = member_runs(node, w.ws), {}
    for _, run in ipairs(runs) do run_at[run[1]] = run end
    local parts, i = {}, 1
    while i <= #node.children do
      local child, run = node.children[i], run_at[i]
      if run then
        local members = {}
        for _, j in ipairs(run) do
          local leaf = node.children[j]
          members[#members + 1] = name(leaf) .. (is_collapsed(w, leaf.rect[4]) and "" or "*")
        end
        parts[#parts + 1] = "(acc " .. table.concat(members, " ") .. ")"
        i = run[#run] + 1
      else
        parts[#parts + 1] = child.kind and write(child) or name(child)
        i = i + 1
      end
    end
    if not node.kind or (node.kind == "col" and #runs == 1 and #runs[1] == #node.children) then
      return parts[1]
    end
    return "(" .. node.kind .. " " .. table.concat(parts, " ") .. ")"
  end
  local tree = read_layout(w.window, w.ws)
  return tree and write({ children = { tree } }) or "()"
end

-- The leaf beside `rect` in `direction` that shares most of that edge.
local function neighbour(tree, rect, direction)
  local x, y, width, height = rect[1], rect[2], rect[3], rect[4]
  local best, most
  local function visit(node)
    if node.kind then
      for _, child in ipairs(node.children) do visit(child) end
      return
    end
    local r, gap, overlap = node.rect, nil, nil
    if direction == "left" or direction == "right" then
      gap = direction == "left" and r[1] + r[3] - x or r[1] - (x + width)
      overlap = math.min(y + height, r[2] + r[4]) - math.max(y, r[2])
    else
      gap = direction == "up" and r[2] + r[4] - y or r[2] - (y + height)
      overlap = math.min(x + width, r[1] + r[3]) - math.max(x, r[1])
    end
    if math.abs(gap) < 0.001 and overlap > 0.001 and (not best or overlap > most) then
      best, most = node, overlap
    end
  end
  visit(tree)
  return best
end

-- The index of the first of the largest `heights`, other than `except`.
local function largest(heights, except)
  local result
  for i, height in ipairs(heights) do
    if i ~= except and (not result or height > heights[result]) then result = i end
  end
  return result
end

-- Where focus enters an accordion from outside it, given its `members` and
-- their `heights`: the member last left if it is still open, otherwise the
-- largest. Rex itself would pick the nearest pane, often a one-row strip at
-- the column's end.
local function entry_index(w, members, heights)
  for i, member in ipairs(members) do
    if w.ws.members[member.id].selected and not is_collapsed(w, heights[i]) then return i end
  end
  return largest(heights)
end

local function entry_member(w, id)
  local a = accordion(w, id)
  return a and a.members[entry_index(w, a.members, a.heights)].id
end

-- Focus logical member `target`, first giving it the largest member's space
-- if it is collapsed. `w` must be synced.
local function expand(w, target)
  if not w.ws.members[target] then error("Focus a tool in an accordion before expanding it", 0) end
  local a = accordion(w, target)
  local donor = a and largest(a.heights, a.index)
  -- An already open split keeps its height. A collapsed member takes the
  -- largest member's space; other manually opened splits stay put.
  if donor and is_collapsed(w, a.heights[a.index]) then
    local heights = a.heights
    heights[a.index] = heights[a.index] + heights[donor] - w.strip
    heights[donor] = w.strip
    apply_heights(w, a, heights)
  end
  focus_visible(w, target)
  return { tool = w.ws.members[target].label, window_id = w.window.window_id }
end

-- The visible tool labeled `name`, if any.
local function tool_named(w, name)
  for live, tool in pairs(w.ws.members) do
    -- Workspaces opened before the native browser keep their running Yazi pane.
    if (tool.label == name or name == "Files" and tool.label == "Yazi")
      and visible_id(w.window, w.ws, live) then return live end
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

-- Make the window's strips `strip` tall: the share of the window one text row
-- needs on the screen showing it now, as a strip measures it (summary.py).
-- Each accordion's largest open member makes up the difference. The session
-- remembers the height, so its next workspace starts with it.
local function fit_strips(w, strip)
  local fitted = {}
  for id in pairs(w.ws.members) do
    local a = accordion(w, id)
    if a and not fitted[a.acc] then
      fitted[a.acc] = true
      local heights, donor = a.heights, largest(a.heights)
      if not is_collapsed(w, heights[donor]) then
        for i, height in ipairs(heights) do
          if is_collapsed(w, height) then
            heights[donor], heights[i] = heights[donor] + height - strip, strip
          end
        end
        if heights[donor] > 2 * strip and set_heights(w, a, heights) then refresh(w) end
      end
    end
  end
  w.strip, w.ws.strip, w.state.strip, w.dirty = strip, strip, strip, true
  sync_summaries(w)
end

-- Each leaf records its accordion, so a change of membership, like one of
-- layout, starts a new undo history.
local function snapshot(window, ws)
  local function copy(node)
    if node.block_id then
      local id = logical_id(ws, node.block_id)
      return { block_id = id, acc = ws.members[id] and ws.members[id].acc }
    end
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
    if node.block_id then return node.block_id .. (node.acc and "@" .. node.acc or "") end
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
      -- A mouse resize, close, new split or accordion edit starts a new
      -- history. Never replay a saved arrangement over an unrelated edit.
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
      local a = accordion(w, focused)
      if a and #a.members > 1 then
        local heights, selected, open = a.heights, a.index, 0
        for _, height in ipairs(heights) do
          if not is_collapsed(w, height) then open = open + 1 end
        end
        -- A strip, or a member sharing the accordion with other open ones,
        -- trades height with them. A member open alone already has the
        -- accordion's height, so it resizes the accordion, like any pane.
        if open > 1 or is_collapsed(w, heights[selected]) then
          if args.grow then
            local remaining = math.min(resize_step,
              sum(heights) - (#heights - 1) * w.strip - heights[selected])
            local neighbors = {}
            for i = 1, #heights do if i ~= selected then neighbors[#neighbors + 1] = i end end
            table.sort(neighbors, function(x, y) return math.abs(x - selected) < math.abs(y - selected) end)
            for _, i in ipairs(neighbors) do
              local delta = math.max(0, math.min(remaining, heights[i] - w.strip))
              heights[i], heights[selected], remaining = heights[i] - delta, heights[selected] + delta, remaining - delta
            end
          else
            local receiver = largest(heights, selected)
            local delta = math.max(0, math.min(resize_step, heights[selected] - w.strip))
            heights[selected], heights[receiver] = heights[selected] - delta, heights[receiver] + delta
          end
          return set_heights(w, a, heights)
        end
      end
      -- An accordion trades height with the next pane in its column, or the
      -- one above at the bottom. Beside another accordion, that one's largest
      -- member gives or takes it, so its strips stay strips. Rex's own
      -- dividers cannot do this: none need lie between two accordions.
      local col = a and a.col
      local beside = col and (a.last < #col.children and a.last + 1 or a.first - 1)
      if beside and beside >= 1 then
        local sizes, me, giver = {}, a.first + a.index - 1, beside
        for i, child in ipairs(col.children) do sizes[i] = child.rect[4] end
        local next_to = col.children[beside]
        local other = next_to.id and w.ws.members[next_to.id] and accordion(w, next_to.id)
        if other then giver = other.first + largest(other.heights) - 1 end
        local floor, step = min_ratio * col.rect[4], resize_step * col.rect[4]
        local delta = args.grow and math.max(0, math.min(step, sizes[giver] - floor))
          or -math.max(0, math.min(step, sizes[me] - floor))
        sizes[me], sizes[giver] = sizes[me] + delta, sizes[giver] - delta
        return set_sizes(w, col, sizes)
      end
      -- An accordion filling its column moves the column's side, never a
      -- divider inside the column.
      for _, parent in ipairs(enclosing_splits(w.window, w.ws, focused)) do
        if not a or parent.split.direction == "horizontal" then
          return nudge(ctx, parent.split, (args.grow and resize_step or -resize_step)
            * (parent.side == "before" and 1 or -1))
        end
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
      local a = accordion(w, focused)
      if a and #a.members > 1 then
        local heights, before = a.heights, math.max(a.index - 1, 1)
        local donor = args.direction == "up" and before or before + 1
        local receiver = args.direction == "up" and before + 1 or before
        local delta = math.max(0, math.min(resize_step, heights[donor] - w.strip))
        heights[donor], heights[receiver] = heights[donor] - delta, heights[receiver] + delta
        return set_heights(w, a, heights)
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
      local member = ws.members[id]
      local focused = logical_id(ws, w.window.focused_block_id) == id
      -- A closed member's height goes to the member focus enters next: one
      -- still open, or else the one above it (below, at the top). The rest of
      -- its column keeps their heights. Rex alone would give it to the closed
      -- block's sibling in its split tree, which may hold several members.
      local a = member and accordion(w, id)
      local heir, sizes
      if a and #a.members > 1 then
        table.remove(a.members, a.index)
        local height = table.remove(a.heights, a.index)
        local k = entry_index(w, a.members, a.heights)
        if is_collapsed(w, a.heights[k]) then k = math.max(a.index - 1, 1) end
        heir, sizes = a.members[k].id, {}
        for _, child in ipairs(a.col.children) do
          if child.id ~= id then
            sizes[#sizes + 1] = child.rect[4] + (child.id == heir and height or 0)
          end
        end
      end
      checked(rex.call("block.close", { session_id = ctx.session_id, block_id = id }))
      if member and member.summary_id then close_block(w, member.summary_id) end
      ws.members[id], w.dirty = nil, true
      -- Show the program of a strip that grows now, not at the next key, and
      -- keep focus in the accordion.
      if member and refresh(w) then
        local left = heir and accordion(w, heir)
        if left and set_sizes(w, left.col, sizes) then refresh(w) end
        sync_summaries(w)
        if focused and heir then focus_visible(w, heir) end
      end
    end)
  end,
}

-- The first free "zsh N" label, numbering from 2 after the original.
local function new_terminal_label(ws)
  local used = {}
  for _, member in pairs(ws.members) do used[member.label] = true end
  local n = 2
  while used["zsh " .. n] do n = n + 1 end
  return "zsh " .. n
end

-- With focus in an accordion, a new terminal joins it below the focused
-- member. Like a strip that expands, it takes the largest member's space and
-- that member collapses. Anywhere else the app splits the focused pane as usual.
action{
  name = "workspace_new_pane",
  title = "New pane; in an accordion, a new member",
  category = "Pane",
  run = function(ctx)
    local w = open_workspace(ctx)
    local added = w and w.ws.members[w.id] and update_workspace(w, function()
      sync_summaries(w)
      local a = accordion(w, w.id)
      if not a then return nil end
      local heights, focused = a.heights, a.index
      -- The largest member gives its space, the focused one if it is as large.
      local donor = largest(heights)
      if heights[focused] > heights[donor] - 0.000001 then donor = focused end
      local final = {}
      for i, height in ipairs(heights) do
        final[#final + 1] = i == donor and w.strip or height
        if i == focused then final[#final + 1] = heights[donor] - w.strip end
      end
      local label = new_terminal_label(w.ws)
      local id = checked(rex.session.new_block{
        session_id = ctx.session_id, label = label, flavor = terminal .. ".shell",
        options = { cwd = cwd_for({ block_id = w.id }, nil, w.ws.project) },
      }).block_id
      w.ws.members[id], w.dirty = { label = label, acc = a.acc }, true
      -- When the focused member is the largest, as when it is expanded, this
      -- split alone gives both their final heights.
      checked(rex.session.move_block{
        session_id = ctx.session_id, block_id = id, anchor_block_id = a.members[focused].visible,
        direction = "vertical", side = "after",
        ratio = donor == focused and w.strip / heights[focused] or 0.5,
      })
      w.blocks[id] = "placed"
      refresh(w)
      apply_heights(w, accordion(w, id), final)
      focus_visible(w, id)
      return { tool = label, block_id = id }
    end)
    if added then return added end
    rex.client.queue("pane.split.auto")
  end,
}

action{
  name = "workspace_describe",
  title = "Describe workspace layout",
  category = "Pane",
  run = function(ctx)
    local w = open_workspace(ctx)
    return w and { layout = describe(w) }
  end,
}

-- Members `ids` leave their accordions and show their programs, which must
-- come before closing their summaries: closing a summary closes a program it
-- hid. Call after giving them room.
local function leave(w, ids)
  local replaced = false
  for _, id in ipairs(ids) do
    local shown = visible_id(w.window, w.ws, id)
    if shown and shown ~= id then
      replace_block(w, shown, id)
      replaced = true
    end
    local summary = w.ws.members[id].summary_id
    if summary then close_block(w, summary) end
    w.ws.members[id] = nil
  end
  w.dirty = true
  if replaced then refresh(w) end
end

-- Slurp, as in paredit: the block beside the focused accordion in `direction`
-- joins it as a strip, at the top from above and otherwise at the bottom.
-- From above or below it already shares the column, so its height goes to
-- the largest member, and barf gives it back. From the side it moves in,
-- leaving its space to its old neighbours.
local function slurp(w, a, direction)
  local top, bottom = a.members[1], a.members[#a.members]
  local vertical = direction == "up" or direction == "down"
  local edge = vertical
    and { top.rect[1], top.rect[2], top.rect[3], bottom.rect[2] + bottom.rect[4] - top.rect[2] }
    or a.members[a.index].rect
  local target = neighbour(a.tree, edge, direction)
  if not target then return nil end
  local at_top = direction == "up"
  local next_to = a.col.children[at_top and a.first - 1 or a.last + 1]
  -- A member of another accordion moves over to this one.
  local member = w.ws.members[target.id] or { label = find_block(w.window, target.visible).label }
  member.acc, member.selected = a.acc, nil
  local heights = a.heights
  local donor = largest(heights)
  if vertical and next_to and next_to.id == target.id then
    member.outside = target.rect[4]
    heights[donor] = heights[donor] + target.rect[4] - w.strip
  else
    checked(rex.session.move_block{
      session_id = w.ctx.session_id, block_id = target.visible,
      anchor_block_id = (at_top and top or bottom).visible,
      direction = "vertical", side = at_top and "before" or "after",
    })
    refresh(w)
    member.outside = nil
    heights[donor] = heights[donor] - w.strip
  end
  table.insert(heights, at_top and 1 or #heights + 1, w.strip)
  w.ws.members[target.id], w.dirty = member, true
  apply_heights(w, accordion(w, w.id), heights)
  return { slurped = member.label }
end

-- An accordion's heights once member `out` leaves through an edge: it takes
-- back `outside`, the height it had when slurped, or else half the
-- accordion's, and the largest member left makes up the difference.
local function give_back(w, heights, out, outside)
  local donor = largest(heights, out)
  if donor then
    local delta = math.min((outside or sum(heights) / 2) - heights[out],
      heights[donor] - w.strip)
    heights[out], heights[donor] = heights[out] + delta, heights[donor] - delta
  end
  return heights
end

-- Barf, as in paredit: the focused accordion's bottom (or top) member leaves
-- through that edge and stays where it is as an ordinary pane. `heights`,
-- if given, stands for the members' current heights.
local function barf(w, a, edge, heights)
  local out = edge == "top" and 1 or #a.members
  local leaving = a.members[out].id
  local member = w.ws.members[leaving]
  apply_heights(w, a, give_back(w, heights or a.heights, out, member.outside))
  leave(w, { leaving })
  return { barfed = member.label }
end

-- Splice, as paredit's M-s: the focused accordion dissolves, and its members
-- stay where they are as ordinary panes sharing its height evenly.
local function splice(w, a)
  local share, heights, ids = sum(a.heights) / #a.members, {}, {}
  for i, member in ipairs(a.members) do heights[i], ids[i] = share, member.id end
  apply_heights(w, a, heights)
  leave(w, ids)
  return { spliced = #ids }
end

-- Eject, as niri's expel: the focused member moves to the accordion's bottom
-- and leaves through it, as barf does. It counts as keeping its height on the
-- way, which Rex alone would share out by its split tree, so the column
-- resizes once, to the heights barf gives.
local function eject(w, a)
  local heights = a.heights
  if a.index < #a.members then
    table.insert(heights, table.remove(heights, a.index))
    checked(rex.session.move_block{
      session_id = w.ctx.session_id, block_id = a.members[a.index].visible,
      anchor_block_id = a.members[#a.members].visible, direction = "vertical", side = "after",
    })
    refresh(w)
    a = accordion(w, w.id)
  end
  return barf(w, a, "bottom", heights)
end

-- Split, as paredit's M-S: the focused accordion splits above the focused
-- member, which starts a new accordion. A half left without an open member
-- opens the member next to the split, sharing the largest member's space
-- evenly with it.
local function split(w, a)
  if a.index == 1 then return nil end
  local acc, heights = new_accordion(w), a.heights
  for i = a.index, #a.members do w.ws.members[a.members[i].id].acc = acc end
  for _, half in ipairs({ { 1, a.index - 1, a.index - 1 }, { a.index, #a.members, a.index } }) do
    local open = false
    for i = half[1], half[2] do open = open or not is_collapsed(w, heights[i]) end
    if not open then
      local opening, donor = half[3], largest(heights, half[3])
      local share = (heights[opening] + heights[donor]) / 2
      heights[opening], heights[donor] = share, share
    end
  end
  apply_heights(w, a, heights)
  return { split = true }
end

-- Join, as paredit's M-J: the focused accordion and the one next to it in its
-- column, above or else below, become one. The other's open members collapse
-- and give their space to the focused member, which undoes a split.
local function join(w, a)
  local other
  for _, i in ipairs({ a.first - 1, a.last + 1 }) do
    local child = a.col.children[i]
    if not other and child and child.id and w.ws.members[child.id] then
      other = accordion(w, child.id)
    end
  end
  if not other then return nil end
  local first, last = math.min(a.first, other.first), math.max(a.last, other.last)
  local heights, focused = {}, a.first + a.index - first
  for i = first, last do heights[i - first + 1] = a.col.children[i].rect[4] end
  for i, member in ipairs(other.members) do
    local k = other.first - first + i
    if not is_collapsed(w, heights[k]) then
      heights[focused] = heights[focused] + heights[k] - w.strip
      heights[k] = w.strip
    end
    local record = w.ws.members[member.id]
    record.acc, record.selected = a.acc, nil
  end
  w.dirty = true
  apply_heights(w, { col = a.col, first = first, last = last }, heights)
  return { joined = #heights }
end

-- Each edit gets the focused pane's accordion `a`, with summaries in sync,
-- and focus goes back to the pane after an edit that made a change.
local function accordion_action(name, title, edit, args, check)
  action{
    name = "workspace_" .. name,
    title = "Accordion: " .. title,
    category = "Pane",
    args = args,
    run = function(ctx, given)
      local value = check and check(given or {})
      local w = open_workspace(ctx)
      if not w then return end
      return update_workspace(w, function()
        sync_summaries(w)
        local a = accordion(w, w.id)
        if not a then error("Focus a pane in an accordion first", 0) end
        local result = edit(w, a, value)
        if result then focus_visible(w, w.id) end
        return result
      end)
    end,
  }
end

accordion_action("slurp", "slurp the neighbouring pane", slurp, { direction = "string" }, function(args)
  if not ({ left = true, right = true, up = true, down = true })[args.direction] then
    error("Use left, right, up or down", 0)
  end
  return args.direction
end)
accordion_action("barf", "barf the bottom or top member", barf, { edge = "string?" }, function(args)
  local edge = args.edge or "bottom"
  if edge ~= "bottom" and edge ~= "top" then error("Use bottom or top", 0) end
  return edge
end)
accordion_action("splice", "dissolve the accordion", splice)
accordion_action("eject", "eject the focused member", eject)
accordion_action("split", "split the accordion above the focused member", split)
accordion_action("join", "join the accordion to the one next to it", join)

-- Wrap, as paredit's M-(: the focused pane becomes an accordion of its own,
-- ready to slurp its neighbours.
action{
  name = "workspace_wrap",
  title = "Accordion: wrap the pane in a new accordion",
  category = "Pane",
  run = function(ctx)
    local w = open_workspace(ctx)
    if not w then return end
    if w.ws.members[w.id] then error("This pane is already in an accordion", 0) end
    local block, layer = find_block(w.window, w.id)
    if not (block and layer.kind == "tiled") then error("Focus a tiled pane to wrap it", 0) end
    return update_workspace(w, function()
      w.ws.members[w.id] = { label = block.label, acc = new_accordion(w) }
      return { wrapped = block.label }
    end)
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
      -- Remember the member being left, so focus can come back to it.
      local leaving = ws.members[source]
      if leaving and not leaving.selected then
        for _, member in pairs(ws.members) do
          if member.acc == leaving.acc then member.selected = nil end
        end
        leaving.selected, w.dirty = true, true
      end
      -- Up and down the tool column the next tool is known. Focusing it
      -- directly saves landing on a strip that is about to be replaced.
      local a = accordion(w, source)
      local step = ({ up = -1, down = 1 })[args.direction]
      local neighbor = a and step and a.members[a.index + step]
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
      if target and ws.members[target] then
        -- Entering an accordion lands on its entry member. Moves within one
        -- were handled above, so focus here has either left it or not moved.
        if target ~= source then target = entry_member(w, target) or target end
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
  title = "Coding workspace: Claude, Codex / Cursor, Git, Files, zsh",
  category = "Development",
  args = { cwd = "string?", client_id = "string?" },
  run = function(ctx, args)
    local cwd = cwd_for(ctx, args)
    -- Use the same directory policy as the agent wrappers.
    local work = checked(rex.exec({ "work-dir", cwd }))
    local second = work.ok and "Cursor" or "Codex"
    -- Strips start at the height the session's last fit found, on this screen
    -- most likely, and the strips fit it again if not.
    local strip = load_workspace_state(ctx.session_id).strip or default_strip_height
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
        rex.layout.vertical(1 - 2 * strip,
          pane("Git", cwd, { "lazygit" }),
          rex.layout.vertical(0.5,
            file_pane(cwd),
            pane("zsh", cwd)))),
    })
    local w = open_workspace({ session_id = ctx.session_id, block_id = result.block_ids[1] })
    update_workspace(w, function()
      -- Git, Files and zsh, the layout's last three blocks, form an accordion.
      local acc = new_accordion(w)
      w.ws.strip, w.strip = strip, strip
      w.ws.project, w.dirty = cwd, true
      for i, label in ipairs(tool_labels) do
        w.ws.members[result.block_ids[i + 2]] = { label = label, acc = acc }
      end
      sync_summaries(w)
      expand(w, tool_named(w, "Git"))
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
  run = function(ctx, args) return new_window(ctx, "Terminal", pane("Terminal", cwd_for(ctx, args))) end,
}

action{
  name = "code_tool_expand",
  title = "Tools: Expand focused right-hand tool",
  category = "Development",
  args = { if_focused = "boolean?" },
  run = function(ctx, args) return expand_tool(ctx, nil, args and args.if_focused) end,
}

-- The strips ask for this when one text row no longer fits them, as after the
-- window moves to a screen with another resolution or scale.
action{
  name = "workspace_fit",
  title = "Workspace: Fit strips to one text row",
  category = "Pane",
  args = { strip = "number" },
  run = function(ctx, args)
    local w = open_workspace(ctx)
    if not w or not (args.strip > 0 and args.strip < 0.25) then return nil end
    return update_workspace(w, function()
      sync_summaries(w)
      fit_strips(w, args.strip)
      return { strip = w.strip }
    end)
  end,
}
for _, tool in ipairs(tool_labels) do
  action{
    -- Preserve the existing action ID so old keymaps and callers still work.
    name = tool == "Files" and "code_tool_yazi" or "code_tool_" .. tool:lower(),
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
    run = function(ctx) return new_window(ctx, title, pane(title, cwd_for(ctx), command)) end,
  }
end
action{
  name = "run_yazi", -- Stable action ID for the Files command.
  title = "Files (Rex)",
  category = "Development",
  run = function(ctx) return new_window(ctx, "Files", file_pane(cwd_for(ctx))) end,
}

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
      return new_window(ctx, title, pane(title, dotfiles,
        { "bash", "-c", [[
bash "$1"
status=$?
printf '\nCommand finished (exit %s). Press Enter to close this tab.\n' "$status"
read -r
]], "rex-system-" .. kind, dotfiles .. "/scripts/" .. kind .. "-system.sh" }))
    end,
  }
end

-- What comes back after a server restart. Rex restores each session's
-- windows and blocks, hidden tools included, with their IDs, and the native
-- file browser keeps its folder. Every terminal restarts as a shell in its
-- directory, though, unless a trusted resume rule names its program: by a
-- command the program reported (Claude Code, through Rex's SessionStart hook
-- in config/claude/settings.json, and Rex's built-in rule) or by the program
-- Rex detects in the foreground (these). A detected program comes back as a
-- job of that shell, so quitting it leaves the shell. `rex config check`
-- lists the rules in force. Only the WSL server runs these programs; the
-- Windows loader (windows.lua) shares this file, and a Windows server too old
-- for a rule would stop loading the rest of it.
if action == rex.action then
  rex.set("resume.trust.lazygit", { command = { "lazygit" }, detect = true })
  -- A strip's summary (sync_summaries): its session, its tool and the label.
  rex.set("resume.trust.rex_summary", {
    command = { "rex-summary", rex.match.uuid{ prefix = "session:" },
      rex.match.uuid{ prefix = "block:" }, rex.match.any },
    detect = true,
  })
  -- Nothing reports Codex's session yet, so Codex resumes the newest session
  -- in its directory; two Codex panes in one directory resume the same one.
  -- Its wrapper (home/codex.nix) adds the dropped -c flags again.
  local codex_config = { "drop", values = 1 }
  rex.set("resume.trust.codex_new", {
    command = { "codex" }, flags = { ["-c"] = codex_config },
    detect = true, run = { "codex", "resume", "--last" },
  })
  rex.set("resume.trust.codex_last", {
    command = { "codex", "resume" }, flags = { ["-c"] = codex_config, ["--last"] = "drop" },
    detect = true, run = { "codex", "resume", "--last" },
  })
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
    -- Strips centre their row in this, and are sized for it (summary.py).
    set("pane_padding_y", 4)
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
-- Ctrl+Alt is AltGr on Windows, and the UK layout types a character for
-- AltGr with A, E, I, O, U, 4 or `, which then never reaches Rex as a key.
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
  { "ctrl+alt+shift+1", "code_tool_git", help = "Expand Git / Files / zsh" },
  { "ctrl+alt+shift+2", "code_tool_yazi" },
  { "ctrl+alt+shift+3", "code_tool_zsh" },
  { "ctrl+shift+enter", "code_tool_expand", help = "Expand focused tool" },
  { "ctrl+alt+shift+up", "workspace_resize_height", { direction = "up" },
    help = "Move horizontal divider" },
  { "ctrl+alt+shift+down", "workspace_resize_height", { direction = "down" } },
  "Accordions",
  { "ctrl+alt+shift+0", "workspace_slurp", { direction = "down" },
    help = "Slurp the pane below / above / left / right" },
  { "ctrl+alt+shift+9", "workspace_slurp", { direction = "up" } },
  { "ctrl+alt+shift+,", "workspace_slurp", { direction = "left" } },
  { "ctrl+alt+shift+.", "workspace_slurp", { direction = "right" } },
  { "ctrl+alt+shift+]", "workspace_barf", { edge = "bottom" }, help = "Barf the bottom / top member" },
  { "ctrl+alt+shift+[", "workspace_barf", { edge = "top" } },
  { "ctrl+alt+shift+p", "workspace_eject", help = "Eject (pop out) the focused member" },
  { "ctrl+alt+shift+w", "workspace_wrap", help = "Wrap the pane in an accordion / splice one away" },
  { "ctrl+alt+shift+s", "workspace_splice" },
  { "ctrl+alt+shift+x", "workspace_split", help = "Split the accordion above the pane / join it" },
  { "ctrl+alt+shift+m", "workspace_join" },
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
  "Collapsed tools show their program, its status and alerts, directory and Git.",
  "Growing a strip opens a split; moving focus keeps other open splits.",
  "A tool open alone resizes its accordion, or the width of a column it fills.",
  "New panes opened from the tools join them, below the focused tool.",
  "Slurp and barf use paredit's keys: ) and ( slurp, } and { barf.",
  "Split and join act on accordions sharing a column; join prefers the one above.",
  "Project picker: Ctrl+G GitHub, Ctrl+N local, Ctrl+U remote, Ctrl+R sessions.",
  "Existing projects reuse their tab; coding tabs show org/repo.",
}

-- The Windows preview can stop dispatching custom action shortcuts while the
-- same actions still work in its palette. Use the key-forwarding path for
-- navigation, so the server executes it directly for the focused pane.
local forwarded = {
  workspace_focus = true, workspace_resize = true, workspace_resize_height = true,
  workspace_move = true, workspace_close = true, code_project = true,
  workspace_slurp = true, workspace_barf = true, workspace_eject = true, workspace_wrap = true,
  workspace_splice = true, workspace_split = true, workspace_join = true,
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
