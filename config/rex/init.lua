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

local function window_for(ctx)
  local view = checked(rex.session.view{})
  local window, active_window
  for _, candidate in ipairs(view.windows) do
    if candidate.window_id == view.active_window_id then active_window = candidate end
    if find_block(candidate, ctx.block_id) then window = candidate end
  end
  return window or active_window
end

local function leaf_rects(node, result)
  result = result or {}
  if node.block_id then result[node.block_id] = node.rect
  elseif node.split then
    leaf_rects(node.split.before, result)
    leaf_rects(node.split.after, result)
  end
  return result
end

local function leaf_ids(node, result)
  result = result or {}
  if node.block_id then result[#result + 1] = node.block_id
  elseif node.split then
    leaf_ids(node.split.before, result)
    leaf_ids(node.split.after, result)
  end
  return result
end

-- Save history across config reloads/reconnects. Separate test state is supplied
-- by the CLI regression runner; no terminal content is written to this file.
local function state_file()
  return os.getenv("REX_WORKSPACE_STATE") or
    ((os.getenv("XDG_STATE_HOME") or os.getenv("HOME") .. "/.local/state") .. "/rex/workspace.json")
end

local function load_workspace_state()
  local file = io.open(state_file(), "r")
  local state = file and rex.json.decode(file:read("*a")) or nil
  if file then file:close() end
  state = state or { windows = {} }
  state.windows = state.windows or {}
  return state
end

local function logical_id(ws, id)
  for live, tool in pairs(ws.tools) do
    if tool.summary_id == id then return live end
  end
  return id
end

local function load_workspace(window)
  local state = load_workspace_state()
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
  return ws, state
end

local function save_workspace(state)
  local path = state_file()
  local file = io.open(path .. ".tmp", "w")
  if not file then
    checked(rex.exec({ "mkdir", "-p", path:match("^(.*)/") }))
    file = assert(io.open(path .. ".tmp", "w"))
  end
  assert(file:write(checked(rex.json.encode(state))))
  assert(file:close())
  assert(os.rename(path .. ".tmp", path))
end

local function window_rects(window)
  local result = {}
  for _, layer in ipairs(window.layers) do leaf_rects(layer.layout, result) end
  return result
end

local function visible_id(window, ws, id)
  local rects = window_rects(window)
  if rects[id] then return id end
  local tool = ws.tools[id]
  return tool and tool.summary_id and rects[tool.summary_id] and tool.summary_id or nil
end

local function focus_visible(ctx, ws, id)
  local window = window_for(ctx)
  local visible = visible_id(window, ws, id)
  if visible then
    checked(rex.session.focus_block{ session_id = ctx.session_id, block_id = visible })
  end
end

local function replace_block(ctx, before, after)
  -- Wrap only this leaf, then remove it. All surrounding dividers retain their
  -- IDs and exact ratios, and both programs remain alive throughout the swap.
  checked(rex.session.move_block{
    session_id = ctx.session_id, block_id = after, anchor_block_id = before,
    direction = "horizontal", side = "after", ratio = 0.5,
  })
  checked(rex.session.detach_block{ session_id = ctx.session_id, block_id = before })
end

-- Summary terminals occupy collapsed slots. The real terminals are detached,
-- so a tiny pane never makes a full-screen program redraw at an unusable size.
local function sync_summaries(ctx, ws, state)
  local window = window_for(ctx)
  local focused = logical_id(ws, window.focused_block_id)
  local rects = window_rects(window)
  local present = {}
  for _, block in ipairs(checked(rex.session.list_blocks{}).blocks) do
    present[block.block_id] = block
  end
  for live, tool in pairs(ws.tools) do
    local summary = tool.summary_id
    if not present[live] or (summary and not present[summary]) then
      -- Closing a visible summary closes its hidden terminal as well. The
      -- renderer handles mouse closes; this also reconciles reloads and races.
      if present[live] and present[live].placement == "detached" then
        rex.call("block.close", { session_id = ctx.session_id, block_id = live })
      end
      if summary and present[summary] then
        rex.call("block.close", { session_id = ctx.session_id, block_id = summary })
      end
      ws.tools[live] = nil
    else
      local visible = rects[live] and live or summary
      local rect = visible and rects[visible]
      if rect then
        local collapsed = is_collapsed(rect[4])
        if collapsed and visible == live then
          if not summary then
            summary = checked(rex.session.new_block{
              session_id = ctx.session_id, label = tool.label,
              flavor = terminal .. ".shell",
              options = { cwd = cwd_for({ block_id = live }), shell = "none", command = { "python3", "-u", os.getenv("REX_WORKSPACE_SUMMARY")
                or (os.getenv("XDG_CONFIG_HOME") or os.getenv("HOME") .. "/.config") .. "/rex/summary.py",
                ctx.session_id, live, tool.label } },
            }).block_id
            tool.summary_id = summary
            -- Persist the pair before either side becomes hidden.
            save_workspace(state)
          end
          replace_block(ctx, live, summary)
        elseif not collapsed and visible == summary then
          replace_block(ctx, summary, live)
        end
      end
    end
  end
  focus_visible(ctx, ws, focused)
  save_workspace(state)
  return window_for(ctx)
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

local function set_heights(ctx, tools, heights)
  local remaining = 1
  for i = 1, #tools - 1 do
    checked(rex.session.resize_pane{
      session_id = ctx.session_id, direction = "vertical",
      before_block_id = tools[i].visible, after_block_id = tools[i + 1].visible,
      ratio = heights[i] / remaining,
    })
    remaining = remaining - heights[i]
  end
end

local function expand_tool(ctx, name)
  local window = window_for(ctx)
  if not window then error("Open a coding workspace first", 0) end
  local ws, state = load_workspace(window)
  window = sync_summaries(ctx, ws, state)
  local target = logical_id(ws, ctx.block_id or window.focused_block_id)
  for live, tool in pairs(ws.tools) do
    if name and tool.label == name and visible_id(window, ws, live) then target = live end
  end
  if not ws.tools[target] then error("Focus Git, Yazi or Terminal before expanding it", 0) end
  local tools, heights, selected = column_tools(window, ws, target)
  local donor = tools and largest_other(heights, selected)
  -- An already open split keeps its height. A collapsed tool takes the
  -- largest tool's accordion space; other manually opened splits stay put.
  if selected and donor and is_collapsed(heights[selected]) then
    heights[selected] = heights[selected] + heights[donor] - collapsed_tool_height
    heights[donor] = collapsed_tool_height
    set_heights(ctx, tools, heights)
    sync_summaries(ctx, ws, state)
  end
  focus_visible(ctx, ws, target)
  return { tool = ws.tools[target].label, window_id = window.window_id }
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

local function restore_snapshot(ctx, ws, saved)
  for _, target in ipairs(saved) do
    for index, live in ipairs(leaf_ids(target.layout)) do
      local window, current = window_for(ctx), {}
      for _, layer in ipairs(window.layers) do
        if layer.layer_id == target.layer_id then
          for i, id in ipairs(leaf_ids(layer.layout)) do current[i] = logical_id(ws, id) end
        end
      end
      if current[index] ~= live then
        checked(rex.session.swap_blocks{ session_id = ctx.session_id,
          block_id = visible_id(window, ws, current[index]),
          other_block_id = visible_id(window, ws, live) })
      end
    end
    local function resize(node)
      if not node.split then return end
      local s, window = node.split, window_for(ctx)
      checked(rex.session.resize_pane{
        session_id = ctx.session_id, direction = s.direction, ratio = s.ratio,
        before_block_id = visible_id(window, ws, first_block(s.before)),
        after_block_id = visible_id(window, ws, first_block(s.after)),
      })
      resize(s.before); resize(s.after)
    end
    resize(target.layout)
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
  local window = window_for(ctx)
  if not window then return end
  local ws, state = load_workspace(window)
  window = sync_summaries(ctx, ws, state)
  local focused = logical_id(ws, ctx.block_id or window.focused_block_id)
  local before = snapshot(window, ws)
  local last = ws.history[#ws.history]
  if last and last.kind == kind and last.block_id == focused
      and last.operation == opposite[operation] and last.after == signature(before) then
    restore_snapshot(ctx, ws, last.before)
    table.remove(ws.history)
  else
    -- A mouse resize, close, or new split starts a new history. Never replay a
    -- saved arrangement over an unrelated structural edit.
    if last and last.after ~= signature(before) then ws.history = {} end
    change(window, ws, focused)
    local after = snapshot(window_for(ctx), ws)
    ws.history[#ws.history + 1] = { kind = kind, operation = operation,
      block_id = focused, before = before, after = signature(after) }
  end
  sync_summaries(ctx, ws, state)
  focus_visible(ctx, ws, focused)
end

action{
  name = "workspace_resize",
  title = "Grow or shrink focused pane",
  category = "Pane",
  args = { grow = "boolean" },
  run = function(ctx, args)
    return edit_workspace(ctx, "resize", args.grow and "grow" or "shrink", function(window, ws, focused)
      local tools, heights, selected = column_tools(window, ws, focused)
      if selected and #tools > 1 then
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
        set_heights(ctx, tools, heights)
        return
      end
      local parent = enclosing_splits(window, ws, focused)[1]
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
    return edit_workspace(ctx, "height", args.direction, function(window, ws, focused)
      local tools, heights, selected = column_tools(window, ws, focused)
      if selected and #tools > 1 then
        local before = selected > 1 and selected - 1 or 1
        local donor = args.direction == "up" and before or before + 1
        local receiver = args.direction == "up" and before + 1 or before
        local delta = math.max(0, math.min(resize_step, heights[donor] - collapsed_tool_height))
        heights[donor], heights[receiver] = heights[donor] - delta, heights[receiver] + delta
        set_heights(ctx, tools, heights)
        return
      end
      for _, parent in ipairs(enclosing_splits(window, ws, focused)) do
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
    return edit_workspace(ctx, "move", args.direction, function(window, ws, focused)
      local source = visible_id(window, ws, focused)
      checked(rex.session.focus_block{ session_id = ctx.session_id, block_id = source })
      checked(rex.session.focus_direction{ session_id = ctx.session_id, direction = args.direction })
      local target = window_for(ctx).focused_block_id
      checked(rex.session.focus_block{ session_id = ctx.session_id, block_id = source })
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
    local window = window_for(ctx)
    if not window then return end
    local ws, state = load_workspace(window)
    local id = logical_id(ws, ctx.block_id or window.focused_block_id)
    local tool = ws.tools[id]
    checked(rex.call("block.close", { session_id = ctx.session_id, block_id = id }))
    if tool and tool.summary_id then
      rex.call("block.close", { session_id = ctx.session_id, block_id = tool.summary_id })
    end
    ws.tools[id], ws.history = nil, {}
    save_workspace(state)
  end,
}

-- Cycle arrangements while keeping terminal processes and focus alive.
action{
  name = "workspace_next_layout",
  title = "Next pane layout: columns / rows / main and stack",
  category = "Pane",
  run = function(ctx)
    local window = window_for(ctx)
    if not window then return end
    local ws, state = load_workspace(window)
    window = sync_summaries(ctx, ws, state)
    local focused = logical_id(ws, ctx.block_id or window.focused_block_id)
    -- Layout cycling gives every tool a normal-sized pane again.
    for live, tool in pairs(ws.tools) do
      if tool.summary_id and visible_id(window, ws, live) == tool.summary_id then
        replace_block(ctx, tool.summary_id, live)
      end
    end
    window = window_for(ctx)
    for _, layer in ipairs(window.layers) do
      if layer.kind == "tiled" then
        local ids = leaf_ids(layer.layout)
        if #ids < 2 then return end
        local mode = (ws.layout_cycle or 0) % 3 + 1
        for i = 2, #ids do
          checked(rex.session.detach_block{ session_id = ctx.session_id, block_id = ids[i] })
        end
        for i = 2, #ids do
          local direction = mode == 1 and "horizontal" or "vertical"
          local ratio = 1 / (#ids - i + 2)
          if mode == 3 and i == 2 then direction, ratio = "horizontal", 0.55 end
          checked(rex.session.move_block{
            session_id = ctx.session_id, block_id = ids[i], anchor_block_id = ids[i - 1],
            direction = direction, side = "after", ratio = ratio,
          })
        end
        ws.layout_cycle, ws.history = mode, {}
        sync_summaries(ctx, ws, state)
        focus_visible(ctx, ws, focused)
        return { layout = ({ "columns", "rows", "main and stack" })[mode] }
      end
    end
  end,
}

action{
  name = "workspace_focus",
  title = "Move workspace focus",
  category = "Development",
  args = { direction = "string" },
  run = function(ctx, args)
    local window = window_for(ctx)
    local ws, state, source
    if window then
      ws, state = load_workspace(window)
      source = logical_id(ws, ctx.block_id or window.focused_block_id)
      -- Start at this client's pane even when another client changed server
      -- focus. A queued key can still name the live terminal or summary that
      -- the last key detached. Resolve its visible partner before focusing it.
      if ctx.block_id then focus_visible(ctx, ws, source) end
      -- Remember the tool being left, so focus can come back to it.
      if ws.tools[source] and ws.selected ~= source then
        ws.selected = source
        save_workspace(state)
      end
    end
    checked(rex.session.focus_direction{
      session_id = ctx.session_id, direction = args.direction,
    })
    window = window_for({ session_id = ctx.session_id })
    if window then
      local block, layer = find_block(window, window.focused_block_id)
      if block and layer.kind == "tiled" and is_tool(block.label) then
        local target = ws and logical_id(ws, block.block_id)
        if source and target and not ws.tools[source] and ws.tools[target] then
          target = selected_tool(window, ws) or target
          return expand_tool({ session_id = ctx.session_id, block_id = target }, ws.tools[target].label)
        end
        return expand_tool({ session_id = ctx.session_id, block_id = block.block_id }, block.label)
      end
    end
  end,
}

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
    expand_tool({ session_id = ctx.session_id, block_id = result.block_ids[1] }, "Git")
    local state = load_workspace_state()
    state.windows[result.window_id].project = cwd
    save_workspace(state)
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
    local state = load_workspace_state()
    for index, window in ipairs(checked(rex.session.view{}).windows) do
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
    return checked(rex.session.new_layer{
      session_id = ctx.session_id, window_id = window and window.window_id,
      bounds = { 0.12, 0.12, 0.76, 0.76 }, focus = true,
      layout = pane("Projects", cwd_for(ctx), { "bash", "-c", [[
"$1" --pick "$2" "$3"
status=$?
if [ "$status" -ne 0 ]; then
  printf '\nPicker failed (exit %s). Press Enter to close.\n' "$status"
  read -r
fi
]], "rex-project-picker", session_picker(), ctx.session_id, client_id }),
    })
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
  run = function(ctx) return expand_tool(ctx) end,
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
  { "ctrl+shift+n", "pane.split.auto", help = "New / close pane" },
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
    local window = window_for(ctx)
    return checked(rex.session.new_layer{
      session_id = ctx.session_id, window_id = window and window.window_id,
      bounds = { 0.12, 0.08, 0.76, 0.84 }, focus = true,
      layout = pane("Rex keybindings", cwd_for(ctx),
        { "bash", "-c", [[printf '%s' "$1"; read -rsn1 _]], "rex-keybindings", help_text() }),
    })
  end,
}
