#!/usr/bin/env python3
"""Render a live, single-line summary for a detached Rex tool pane.

One long-lived `rex do` script (WATCH) holds this strip's connection to Rex.
It hears the session's events, lets each burst settle, asks Rex what changed
over that same connection, and reports only what this strip shows: whether it
is on screen (in the active tab), whether it has focus, whether a Rex app is
attached, the tool's process, and what was reported about the tool: program
status (OSC 7501, as agents and the zsh hook in command-status.zsh send),
progress (OSC 9;4), its title, listening ports, and alerts. An alert is a
desktop notification, a bell, or a status that waits, fails or ends work,
arriving while nobody could see the tool; seeing it clears them. A strip
already on screen that gains focus, as from a click, expands its tool.

A strip is one text row tall, but its height is a share of the window, and
a row's share depends on the screen. The first strip in its window reports
the tallest pane's rows and cell height in pixels, which give the window's
height; when the strips stay too short or too tall for a row on a screen,
it asks the workspace to fit them again (workspace_fit in init.lua).

Git status and directory contents are the things Rex cannot report, so they
are re-read on a timer while the strip is on screen and an app is attached.
Strips showing one repository share each Git read; a file manager's
directory is measured in a thread with a time budget. Off screen, a strip
starts nothing, and in a background tab it waits for a tab switch rather
than reading every view change.
"""
import datetime, fcntl, hashlib, json, math, os, re, select, shutil, signal, stat, subprocess, sys, threading, time, tomllib, unicodedata
from urllib.parse import unquote, urlsplit

REFRESH = 5       # seconds between Git and directory reads while on screen
GIT_FRESH = 1     # a Git read this recent also serves a strip that just appeared
SIZE_TTL = 30     # seconds a directory's size is reused
SIZE_BUDGET = .5  # seconds a size may take; slower ones show as a lower bound
FIT_SETTLE = .5   # seconds strips must stay the wrong height before refitting
REX = ["rex", "--autostart=false"]
CACHE = os.path.join(os.environ["XDG_RUNTIME_DIR"], "rex-summary") if os.environ.get("XDG_RUNTIME_DIR") else None
GIT_STATUS = ["status", "--porcelain=v2", "--branch", "--show-stash"]

# Runs inside `rex do`: one connection hears the events and answers the
# queries, so nothing here starts a process. Writes one JSON line per change.
WATCH = r'''
local own, live, terminal = rex.args.own, rex.args.live, "com.superlogical.terminal"
local filesystem, browser = "com.superlogical.fs", false
local view_stale, clients_stale, process_stale, report_stale = true, true, true, true
local visible, focused, attached, tool_seen, apps, sent = false, false, false, false, {}, {}
local background, quiet, deadline, loaded = false, nil, nil, false
-- What the tool reported. Events keep it current while the strip is hidden,
-- so an alert raised in a background tab is still there when it shows.
local records, title, ports, progress, alerts = {}, nil, nil, nil, {}
-- For fitting strips to a text row: where this strip and its window's
-- tallest pane are, each block's rows and cell height as Rex last sized it,
-- and the measurement last sent.
local layout, sizes, fit_stale, fit_sent = nil, {}, true, nil

local function emit(message)
  io.write(rex.json.encode(message), "\n")
  io.stdout:flush()
end

local function close_own()
  rex.call("block.close", { session_id = rex.session_id, block_id = own })
end

local function leaves(node, out)
  if node.block_id then
    out[#out + 1] = node
  elseif node.split then
    leaves(node.split.before, out)
    leaves(node.split.after, out)
  end
  return out
end

-- This strip's height, and the tallest pane in its window, if this strip is
-- the window's first: other strips are as tall, so one measures for them all.
local function strip_layout(window)
  for _, layer in ipairs(window.layers or {}) do
    if layer.kind == "tiled" and layer.layout then
      local all, height, first, tallest = leaves(layer.layout, {}), nil, nil, nil
      for _, leaf in ipairs(all) do
        if leaf.block_id == own then height = leaf.rect[4] end
      end
      if not height then return nil end
      for _, leaf in ipairs(all) do
        if not first and leaf.rect[4] <= height + 0.000001 then first = leaf.block_id end
        if not tallest or leaf.rect[4] > tallest.rect[4] then tallest = leaf end
      end
      if first ~= own then return nil end
      local creator = terminal
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == tallest.block_id then creator = block.creator_name or terminal end
      end
      return { strip = height, tallest = tallest.block_id, height = tallest.rect[4], creator = creator }
    end
  end
end

-- Whether the strip is on screen, whether it has focus, and whether its tool
-- is on screen. A block is on screen in the session's active window when no
-- other pane is zoomed. Inactive windows are tabs in the background: their
-- blocks are placed but unseen, and background records that this strip is in
-- one.
local function on_screen()
  local view = rex.session.view{}
  if not view then return nil end
  local shown, has_focus, seen = false, false, false
  background = false
  for _, window in ipairs(view.windows or {}) do
    local active = window.window_id == view.active_window_id
    local zoomed = window.tiled_zoomed_block_id
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        local id = block.block_id
        local unhidden = active and not (zoomed and zoomed ~= id)
        if id == own then
          background = not active
          shown, has_focus = unhidden, unhidden and window.focused_block_id == own
          layout = strip_layout(window)
        elseif id == live then
          seen = unhidden
        end
      end
    end
  end
  return shown, has_focus, seen
end

-- Alerts wait for someone to see the tool: one raised while it shows with an
-- app attached is seen already, and seeing the tool clears the rest.
local function raise(kind, value)
  if not (tool_seen and attached) then alerts[kind] = value end
  report_stale = true
end

-- Reports are followed by events; read where they stand once, when first shown.
local function load()
  local reply = rex.block.call(terminal, "program_status", { block_id = live })
  if not reply then return end
  for _, record in ipairs(reply.records or {}) do records[record.id or ""] = record end
  title = rex.block.call(terminal, "title", { block_id = live })
  local open = rex.block.call(terminal, "ports", { block_id = live })
  ports = open and open.ports
  loaded = true
end

local function flush()
  if quiet then quiet:cancel() end
  if deadline then deadline:cancel() end
  quiet, deadline = nil, nil
  if view_stale then
    local shown, has_focus, seen = on_screen()
    if shown ~= nil then view_stale, visible, focused, tool_seen = false, shown, has_focus, seen end
  end
  if clients_stale then
    local reply = rex.session.list_clients{}
    if reply then
      clients_stale, apps = false, {}
      for _, client in ipairs(reply.clients or {}) do
        if client.info and client.info.kind == "app" then
          apps[client.client_id] = client.connection_state ~= "lost"
        end
      end
    end
  end
  attached = false
  for _, connected in pairs(apps) do attached = attached or connected end
  if tool_seen and attached and next(alerts) then alerts, report_stale = {}, true end
  local message = { visible = visible, focused = focused, attached = attached }
  local changed = visible ~= sent.visible or focused ~= sent.focused or attached ~= sent.attached
  if visible and (process_stale or browser and not sent.visible) then
    if browser then
      local location = rex.block.call(filesystem, "pwd", { block_id = live })
      if location then process_stale, message.browser_pwd, changed = false, location.pwd or "", true end
    else
      local process = rex.block.call(terminal, "process", { block_id = live })
      if process then process_stale, message.process, changed = false, process, true end
    end
  end
  if visible and not loaded and not browser then load() end
  -- Hidden, the strip forgets a refit it waited for: measure again on showing.
  if not visible then fit_sent, fit_stale = nil, true end
  if visible and fit_stale then
    fit_stale = false
    local size = layout and sizes[layout.tallest]
    if layout and size == nil then
      -- Sized before this strip started. A size no client asked for is Rex's
      -- default, not the screen's.
      local reply = rex.block.call(layout.creator, "size", { block_id = layout.tallest })
      size = reply and #(reply.desired or {}) > 0 and { rows = reply.rows, cell = reply.cell_height_px } or false
      sizes[layout.tallest] = size
    end
    local fit = layout and size and { strip = layout.strip, height = layout.height,
      rows = size.rows, cell = size.cell } or false
    local function same(a, b)
      return a == b or a and b and a.strip == b.strip and a.height == b.height
        and a.rows == b.rows and a.cell == b.cell
    end
    if not same(fit, fit_sent) then message.fit, fit_sent, changed = fit, fit, true end
  end
  if visible and report_stale then
    local list = {}
    for _, record in pairs(records) do list[#list + 1] = record end
    message.report = { records = list, title = title, ports = ports, progress = progress, alerts = alerts }
    report_stale, changed = false, true
  end
  if changed then
    sent = message
    emit(message)
  end
end

-- One focus key can change the view ten times: query once the burst has
-- been quiet for 100 ms, and at most a second after it began.
local function soon()
  if quiet then quiet:cancel() end
  quiet = rex.after(0.1, flush)
  deadline = deadline or rex.after(1, flush)
end

-- Every key changes the view, but a strip in a background tab appears only
-- when the active window changes, so until then it skips the other changes.
-- It would miss an API call moving it into the active window, which changes
-- only the view; the workspace never does that.
local function view_changed() view_stale, fit_stale = true, true; soon() end
rex.on("session_view_changed", function() if not background then view_changed() end end)
rex.on("active_window_changed", view_changed)

local function on_tool(name, handler)
  rex.on("terminal." .. name, function(_, ev)
    if ev.block_id == live then
      handler(ev.payload or {})
      if visible then soon() end
    end
  end)
end

local function tool_changed() process_stale = true end
on_tool("process_changed", tool_changed)
on_tool("child_exited", tool_changed)
rex.on("fs.pwd_changed", function(_, ev)
  if ev.block_id == live then
    process_stale = true
    if visible then soon() end
  end
end)
on_tool("desktop_notification", function(p) raise("notification", { title = p.title, body = p.body }) end)
on_tool("bell", function() raise("bell", true) end)
on_tool("program_status_changed", function(p)
  local before, record = records[p.id], p.record or {}
  records[p.id] = record
  -- Reports repeat; a new state that waits, fails or ends work is the alert.
  local state, was = record.state, before and before.state
  if state ~= was and (state == "blocked" or state == "error" or state == "done"
      or state == "idle" and was == "working") then
    raise("status", true)
  elseif state == "working" then
    alerts.status = nil  -- Working again, it no longer waits for anyone.
  end
  report_stale = true
end)
on_tool("program_status_removed", function(p)
  for _, id in ipairs(p.ids or {}) do records[id] = nil end
  report_stale = true
end)
on_tool("progress_report", function(p)
  progress = p.state ~= "remove" and p or nil
  report_stale = true
end)
on_tool("title_changed", function(p) title, report_stale = p, true end)
on_tool("ports_changed", function(p) ports, report_stale = p.ports, true end)

-- A pane's rows change with the window's height, and its cell height with
-- the screen's scale.
local function size_changed(_, ev)
  local p = ev.payload or {}
  sizes[ev.block_id] = { rows = p.rows, cell = p.cell_height_px }
  if visible then fit_stale = true; soon() end
end
rex.on("terminal.size_changed", size_changed)
rex.on("fs.size_changed", size_changed)

rex.on("block_closed", function(_, ev)
  if ev.block_id == live then close_own() end
end)

-- Every CLI call attaches a client too. Ask which clients are apps only while
-- none is known; an app leaving or losing its connection is known already.
rex.on("client_connected", function()
  if not attached then clients_stale = true; soon() end
end)
rex.on("client_disconnected", function(_, ev)
  if apps[ev.client_id] ~= nil then apps[ev.client_id] = nil; soon() end
end)
rex.on("client_connection_changed", function(_, ev)
  if apps[ev.client_id] ~= nil then
    apps[ev.client_id] = ev.connection_state ~= "lost"
    soon()
  end
end)

-- Every session's destruction reaches this handler, not only this one's.
rex.on("session_destroyed", function(_, ev)
  if ev.session_id == rex.session_id then
    emit({ destroyed = true })
    rex.stop(0)
  end
end)

-- Events are already being heard, so no change slips past these reads.
local present = false
for _, block in ipairs(assert(rex.session.list_blocks{}).blocks or {}) do
  if block.block_id == live then
    present = true
    browser = block.flavor == filesystem .. ".browser"
  end
end
if not present then close_own() end
flush()
'''

CLOSE_DETACHED = r'''
for _, block in ipairs((rex.session.list_blocks{} or {}).blocks or {}) do
  if block.block_id == rex.args.live and block.placement == "detached" then
    rex.call("block.close", { session_id = rex.session_id, block_id = block.block_id })
  end
end
'''


# Naming. A program is named by the shell that started it, which reports the
# command's leading words (config/rex/command-status.zsh), and says what it
# is doing in its own reports. Anything else is named from Rex's process
# details, which leave out the arguments after argv[0] as they can hold secrets.

SHELLS = {"sh", "bash", "zsh", "fish", "dash", "ksh", "mksh", "tcsh", "csh", "nu", "elvish", "xonsh"}
INTERPRETER = re.compile(r"(python|pypy|node|bun|deno|ruby|perl|php|lua|luajit)[\d.]*$")
# A script with one of these names is named with its directory too.
GENERIC_SCRIPTS = {"index", "main", "__main__", "__init__", "cli", "app", "run", "start"}
# Strips for these show their directory's contents.
FILE_MANAGERS = {"yazi", "lf", "ranger", "nnn", "mc", "broot", "vifm", "xplr", "superfile", "spf"}


def clean(text):
    return ''.join(c if not unicodedata.category(c).startswith('C') else ' ' for c in text)


def tidy(word):
    """An executable's name: no directory, login dash, or Nix wrapper dot and suffix."""
    word = os.path.basename(word).lstrip("-")
    if word.startswith(".") and word.endswith("-wrapped"):
        word = word[1:-len("-wrapped")]
    return word


def leading(text):
    """A command's leading words, as the zsh hook reports them: at most three,
    up to the first flag, leaving out assignments, URLs and addresses."""
    words = []
    for word in text.split():
        if word.startswith("-"):
            if words:
                break
        elif not any(mark in word for mark in ("=", "://", "@")):
            words.append(word)
            if len(words) == 3:
                break
    if words:
        words[0] = tidy(words[0])
    return " ".join(words)


def package_bin(script):
    """The command a script provides, for a script in a package or bin directory."""
    parts = script.split("/")
    if "node_modules" in parts:
        rest = parts[len(parts) - parts[::-1].index("node_modules"):]
        if rest[:1] == [".bin"] and len(rest) > 1:
            return tidy(rest[1])
        if rest[:1] and rest[0].startswith("@") and len(rest) > 1:
            return rest[1]
        if rest:
            return rest[0]
    if len(parts) > 1 and parts[-2] == "bin":
        return os.path.splitext(tidy(parts[-1]))[0]
    return None


def script_name(script):
    base = os.path.basename(script)
    parent = os.path.basename(os.path.dirname(script))
    if os.path.splitext(base)[0] in GENERIC_SCRIPTS and parent:
        return f"{parent}/{base}"
    return base


def program(fg):
    """A process's name from Rex's details, or None for a shell at its prompt:
    an interpreter by its script, a Nix wrapper by what it wraps, and a
    process that titled itself, as npm does, by the title's leading words."""
    argv0, name = fg.get("argv0") or "", tidy(fg.get("name") or "")
    if " " in argv0 and not argv0.startswith("/"):
        return clean(leading(argv0)) or None
    base = tidy(argv0) or name
    script = fg.get("script")
    interpreter = INTERPRETER.match(base) or INTERPRETER.match(name)
    if script:
        return package_bin(script) or f"{interpreter.group(1) if interpreter else base} {script_name(script)}"
    if base in SHELLS or name in SHELLS:
        return None
    return interpreter.group(1) if interpreter else base


def owner(record):
    return (record.get("owner") or {}).get("pid")


def launcher_report(process, records):
    """The working report a process that started the foreground program made
    about it, as a shell's hook does for the command it runs."""
    ancestors = {a.get("pid") for a in as_list(process.get("ancestors")) if isinstance(a, dict)}
    return next((r for r in records if r.get("state") in ("working", "blocked")
                 and r.get("title") and owner(r) in ancestors), None)


def own_records(process, records):
    """The reports the foreground program made itself."""
    fg = process.get("foreground") or process.get("child") or {}
    return [r for r in records if owner(r) in (None, fg.get("pid"))]


def reported_at(record):
    """When a record was reported, in seconds since the epoch."""
    try:
        stamp = re.sub(r"(\.\d{6})\d+", r"\1", record["updated_at"]).replace("Z", "+00:00")
        return datetime.datetime.fromisoformat(stamp).timestamp()
    except (KeyError, TypeError, ValueError):
        return None


# Git: branch, upstream distance, changes by kind, stashes, and any operation
# in progress, read with one `git status`.

def parse_git(text):
    info = {"branch": None, "oid": None, "ahead": 0, "behind": 0, "staged": 0, "modified": 0,
            "untracked": 0, "conflicts": 0, "stash": 0}
    for line in text.splitlines():
        if line.startswith("# branch.head "):
            head = line[len("# branch.head "):]
            info["branch"] = None if head == "(detached)" else head
        elif line.startswith("# branch.oid "):
            oid = line[len("# branch.oid "):]
            info["oid"] = None if oid == "(initial)" else oid[:7]
        elif line.startswith("# branch.ab "):
            ahead, behind = line[len("# branch.ab "):].split()
            info["ahead"], info["behind"] = int(ahead), -int(behind)
        elif line.startswith("# stash "):
            info["stash"] = int(line[len("# stash "):])
        elif line[:2] in ("1 ", "2 "):
            info["staged"] += line[2] != "."
            info["modified"] += line[3] != "."
        elif line.startswith("u "):
            info["conflicts"] += 1
        elif line.startswith("? "):
            info["untracked"] += 1
    return info


def git_operation(root):
    path = os.path.join(root, ".git")
    try:
        if os.path.isfile(path):
            with open(path) as f:
                path = os.path.join(root, f.read().strip().removeprefix("gitdir: "))
    except OSError:
        return None
    for entry, operation in [("rebase-merge", "rebase"), ("rebase-apply", "rebase"), ("MERGE_HEAD", "merge"),
                             ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert"),
                             ("BISECT_LOG", "bisect")]:
        if os.path.exists(os.path.join(path, entry)):
            return operation
    return None


def git_read(root):
    g = subprocess.run(["git", "--no-optional-locks", "-C", root, *GIT_STATUS],
                       capture_output=True, text=True, timeout=2)
    if g.returncode != 0 or not g.stdout.startswith("# branch."):
        return None
    info = parse_git(g.stdout)
    info["operation"], info["root"] = git_operation(root), root
    return info


def repo_root(cwd):
    while not os.path.exists(os.path.join(cwd, '.git')):
        parent = os.path.dirname(cwd)
        if parent == cwd:
            return None
        cwd = parent
    return cwd


def git_status(cwd, max_age):
    """The repository's status, or None outside one, and when it was read.

    Strips showing the same repository share one read: a read younger than
    max_age is reused, and the lock lets one strip run Git while the others
    wait for its answer. Outside a repository no Git runs at all.
    """
    root = repo_root(cwd)
    if root is None:
        return None, time.monotonic()
    if CACHE is None:
        return git_read(root), time.monotonic()
    os.makedirs(CACHE, mode=0o700, exist_ok=True)
    path = os.path.join(CACHE, hashlib.sha256(root.encode()).hexdigest()[:32])
    with open(os.open(path, os.O_RDWR | os.O_CREAT, 0o600), "r+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        try:
            read_at, info = json.load(f)
            if 0 <= time.monotonic() - read_at < max_age and (info is None or isinstance(info, dict)):
                return info, read_at
        except (ValueError, TypeError):
            pass
        info, read_at = git_read(root), time.monotonic()
        f.seek(0)
        f.truncate()
        json.dump([read_at, info], f)
        return info, read_at


# A file manager's directory: what it lists, and its disk usage as du -sx
# counts it. Measured in a thread, so a slow or huge directory never holds up
# the strip, and a size that runs out of time shows as a lower bound.

def entries(path):
    """Directories and files in path, leaving out hidden ones."""
    dirs = files = 0
    with os.scandir(path) as listing:
        for entry in listing:
            if entry.name.startswith("."):
                continue
            try:
                is_dir = entry.is_dir()
            except OSError:
                is_dir = False
            dirs, files = dirs + is_dir, files + (not is_dir)
    return dirs, files


def disk_usage(path, deadline):
    """Bytes used under path on its filesystem, and whether all were counted."""
    top = os.stat(path)
    total, linked, pending = top.st_blocks * 512, set(), [path]
    while pending:
        if time.monotonic() > deadline:
            return total, False
        try:
            with os.scandir(pending.pop()) as listing:
                for entry in listing:
                    try:
                        st = entry.stat(follow_symlinks=False)
                    except OSError:
                        continue
                    if st.st_dev != top.st_dev:
                        continue
                    if stat.S_ISDIR(st.st_mode):
                        pending.append(entry.path)
                    elif st.st_nlink > 1:
                        if st.st_ino in linked:
                            continue
                        linked.add(st.st_ino)
                    total += st.st_blocks * 512
        except OSError:
            pass
    return total, True


class Directory:
    """The latest measure of the directory a file manager shows, read in a
    thread. A directory changed mid-read is read as soon as that read ends."""

    def __init__(self, wake):
        self.wake, self.path, self.measure, self.sized_at, self.busy = wake, None, None, None, False
        self.lock = threading.Lock()

    def refresh(self, path):
        with self.lock:
            if path != self.path:
                self.path, self.measure, self.sized_at = path, None, None
            if self.busy:
                return
            self.busy = True
        self._start(path)

    def _start(self, path):
        size = self.sized_at is None or time.monotonic() - self.sized_at >= SIZE_TTL
        threading.Thread(target=self._read, args=(path, size), daemon=True).start()

    def _read(self, path, size):
        try:
            dirs, files = entries(path)
            if size:
                used, complete = disk_usage(path, time.monotonic() + SIZE_BUDGET)
            else:
                used, complete = (self.measure or {}).get("size"), (self.measure or {}).get("complete")
            measure = {"dirs": dirs, "files": files, "size": used, "complete": complete}
        except Exception:
            measure = None
        with self.lock:
            if path != self.path:
                return self._start(self.path)
            self.measure, self.busy = measure, False
            if size and measure:
                self.sized_at = time.monotonic()
        try:
            os.write(self.wake, b"d")
        except OSError:
            pass


# Fitting. Rex sizes splits as shares of the window, not in rows. A strip is
# a text row and the pane's padding above and below it (pane_padding_y in
# windows-config.ini, scaled with the screen like the font), with a little
# to spare for the dividers.
ROW_SHARE = 1.6


def strip_height(fit):
    """The share of the window that holds one text row and a pane's padding,
    from the tallest pane's rows, cell height in pixels and share of the
    window; None without them. A pane's rows leave part of a row unused, so
    the window measures a little short and the strip errs a little tall."""
    if not isinstance(fit, dict) or not all(
            isinstance(fit.get(key), (int, float)) and fit[key] > 0 for key in ("rows", "cell", "height")):
        return None
    window = fit["rows"] * fit["cell"] / fit["height"]
    return round(math.ceil(fit["cell"] * ROW_SHARE) / window, 4)


def refit(fit):
    """The height to fit the strips to, if they are too short for their row
    and padding, or a tenth too tall, which would push the row off centre;
    otherwise None."""
    needed = strip_height(fit)
    if needed is None or needed >= .25 or needed * .95 <= fit.get("strip", 0) <= needed * 1.1:
        return None
    return needed


# Drawing, in the Starship prompt's powerline blocks, order and colours, as a
# status line: the blocks start at the left edge, and the prompt's darkest
# block colour fills the rest of the width. A segment is a priority, the
# block it goes in, and its variants, longest first, each a list of (text,
# SGR attributes) spans. Too wide a line shortens, then leaves out, the
# least important segment, then the next, and cuts what is left.

RESET, BOLD = "\x1b[0m", "1"
BELL, SEPARATOR = "", ""
GAP = "  "
# The prompt's blocks, left to right, and the Starship modules whose colours
# each takes, in order of preference.
BLOCKS = {
    "identity": ["os", "username"],
    "directory": ["directory"],
    "git": ["git_branch", "git_status"],
    "activity": ["nodejs", "python", "rust", "golang", "c", "java"],
    "details": ["gcloud", "kubernetes", "docker_context", "conda", "time"],
}
# Palette colours a block takes on to say something: waiting or failed, done,
# or an unseen notification.
TONES = {"red": "color_red", "green": "color_green", "purple": "color_purple"}
# Directory settings as Starship's defaults, then this prompt's colours, for
# when starship.toml is missing or leaves something out.
PROMPT = {"truncation_length": 3, "truncate_to_repo": True, "truncation_symbol": "",
          "home_symbol": "~", "substitutions": {}}
LOOK = PROMPT | {
    "identity": ("38;2;40;44;52", "48;2;209;154;102"), "directory": ("38;2;40;44;52", "48;2;229;192;123"),
    "git": ("38;2;40;44;52", "48;2;86;182;194"), "activity": ("38;2;40;44;52", "48;2;97;175;239"),
    "details": ("38;2;171;178;191", "48;2;62;68;81"), "red": "48;2;224;108;117",
    "green": "48;2;152;195;121", "purple": "48;2;198;120;221", "branch_symbol": "",
    "fill": "48;2;40;44;52",
}
ANSI = ["black", "red", "green", "yellow", "blue", "purple", "cyan", "white"]
ATTRIBUTES = {"bold", "italic", "underline", "dimmed", "inverted", "blink", "hidden", "strikethrough", "none"}


def width(text):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in text)


def span_width(spans):
    return sum(width(text) for text, _ in spans)


def color(value, palette, ground):
    """The SGR for a Starship colour (a palette name, #rrggbb, 0-255 or an ANSI
    name) as a foreground (ground "3") or background ("4"), or None."""
    for _ in range(3):
        value = palette.get(value, value)
    value = str(value).strip().lower()
    if re.fullmatch(r"#[0-9a-f]{6}", value):
        return f"{ground}8;2;" + ";".join(str(int(value[i:i + 2], 16)) for i in (1, 3, 5))
    if value.isdigit() and int(value) < 256:
        return f"{ground}8;5;{value}"
    name = value.removeprefix("bright-").replace("magenta", "purple")
    if name in ANSI:
        prefix = ("9" if ground == "3" else "10") if value.startswith("bright-") else ground
        return f"{prefix}{ANSI.index(name)}"
    return None


def module_colors(module, palette):
    """A module's foreground and background, from its style and the styles in its format."""
    fg = bg = None
    for style in [module.get("style", "")] + re.findall(r"\]\(([^)]*)\)", module.get("format", "")):
        for token in style.split():
            if token.startswith("bg:"):
                bg = color(token[3:], palette, "4") or bg
            elif token.startswith("fg:"):
                fg = color(token[3:], palette, "3") or fg
            elif token not in ATTRIBUTES and not token.startswith("$"):
                fg = color(token, palette, "3") or fg
    return fg, bg


def prompt_look():
    """The Starship prompt's directory settings and colours, from starship.toml."""
    path = os.environ.get("STARSHIP_CONFIG") or os.path.expanduser("~/.config/starship.toml")
    try:
        with open(path, "rb") as f:
            config = tomllib.load(f)
    except (OSError, ValueError):
        config = {}
    palette = config.get("palettes", {}).get(config.get("palette"), {})
    directory = config.get("directory", {})
    look = dict(LOOK, **{key: directory[key] for key in PROMPT if key in directory})
    for block, modules in BLOCKS.items():
        for name in modules:
            fg, bg = module_colors(config.get(name, {}), palette)
            if bg:
                look[block] = (fg or LOOK[block][0], bg)
                break
    for tone, name in TONES.items():
        look[tone] = color(name, palette, "4") or LOOK[tone]
    # The prompt's last block, the time, is its darkest.
    look["fill"] = module_colors(config.get("time", {}), palette)[1] or LOOK["fill"]
    look["branch_symbol"] = config.get("git_branch", {}).get("symbol", LOOK["branch_symbol"]).strip()
    return look


def as_hex(background):
    """A 24-bit background SGR as #rrggbb, or None."""
    match = re.fullmatch(r"48;2;(\d+);(\d+);(\d+)", background)
    return "#" + "".join(f"{int(c):02x}" for c in match.groups()) if match else None


def as_foreground(background):
    """The SGR drawing a background colour as a foreground, for a separator."""
    return "9" + background[3:] if background.startswith("10") else "3" + background[1:]


def human_size(size):
    for unit in ["B", "K", "M", "G", "T"]:
        if size < 1024 or unit == "T":
            return f"{size:.1f}{unit}" if unit != "B" and size < 10 else f"{size:.0f}{unit}"
        size /= 1024


def duration(seconds):
    seconds = int(seconds)
    if seconds < 60:
        return f"{seconds}s"
    if seconds < 3600:
        return f"{seconds // 60}m"
    return f"{seconds // 3600}h{seconds % 3600 // 60:02d}m"


def short_path(cwd, home, root, prompt=PROMPT):
    """The directory as the prompt shows it, then with fewer directories.

    Inside a repository other than home, the path starts at the repository's
    name; otherwise home is the home symbol. Substitutions replace text in
    that, and only the last truncation_length directories are kept, after
    the truncation symbol. Each narrower form keeps one directory fewer."""
    if prompt["truncate_to_repo"] and root and root != home and (cwd == root or cwd.startswith(root + "/")):
        shown, contracted = os.path.basename(root) + cwd[len(root):], True
    elif home and (cwd == home or cwd.startswith(home + "/")):
        shown, contracted = prompt["home_symbol"] + cwd[len(home):], False
    else:
        shown, contracted = cwd, False
    for old, new in prompt["substitutions"].items():
        shown = shown.replace(old, new)
    absolute = shown.startswith("/")
    parts = [part for part in shown.split("/") if part] if absolute else shown.split("/")
    variants = []
    for keep in range(max(1, prompt["truncation_length"]), 0, -1):
        if len(parts) > keep:
            path = prompt["truncation_symbol"] + "/".join(parts[-keep:])
        else:
            path = (prompt["truncation_symbol"] if contracted else "") + shown
        if path not in variants:
            variants.append(path)
    return variants


def as_list(value):
    return list(value.values()) if isinstance(value, dict) else list(value or [])


STATE_ORDER = ["blocked", "error", "working", "done", "idle"]
WAITING = {"permission": "needs permission", "question": "has a question", "auth": "needs a password"}


def headline(records):
    """The most pressing status record: waiting before failed before working."""
    records = [r for r in as_list(records) if isinstance(r, dict)]
    rank = lambda r: STATE_ORDER.index(r.get("state")) if r.get("state") in STATE_ORDER else len(STATE_ORDER)
    return min(records, key=rank, default=None)


def status_segment(record, alerted):
    """The status text, and the tone its block takes."""
    state = record.get("state") if record else None
    progress = record.get("progress") if record else None
    if state == "working":
        text, tone = "● working", None
    elif state == "blocked":
        text, tone = "▲ " + WAITING.get(record.get("kind"), "blocked"), "red"
    elif state == "error":
        text, tone = "✗ error", "red"
    elif state == "done":
        text, tone = "✓ done", "green"
    elif alerted:
        text, tone = "✓ finished", "green"
    else:
        return None, None
    if progress is not None:
        text += f" {progress}%"
    attributes = BOLD if alerted else ""
    return [[(text, attributes)], [(text[0], attributes)]], tone


def git_segment(info, symbol):
    """Branch, any operation, then changes in the order Starship lists them."""
    if info is None:
        return None
    head = " ".join(filter(None, [symbol, info["branch"] or "@" + (info["oid"] or "initial"),
                                  info.get("operation")]))
    marks = [("=", info["conflicts"]), ("$", info["stash"]), ("!", info["modified"]), ("+", info["staged"]),
             ("?", info["untracked"]), ("⇡", info["ahead"]), ("⇣", info["behind"])]
    full = " ".join([head] + [f"{mark}{count}" for mark, count in marks if count])
    return [[(full, "")], [(head, "")]] if full != head else [[(head, "")]]


def directory_segment(measure):
    if not measure:
        return None
    dirs, files = measure["dirs"], measure["files"]
    counts = f"{dirs} dir{'s' * (dirs != 1)}, {files} file{'s' * (files != 1)}"
    if measure.get("size") is None:
        return [[(counts, "")]]
    size = ("" if measure.get("complete") else "≥") + human_size(measure["size"])
    return [[(f"{counts}, {size}", "")], [(size, "")]]


def alert_segments(alerts):
    """The unseen alerts' own text; a status alert brightens the status instead."""
    note = alerts.get("notification")
    if isinstance(note, dict):
        text = ": ".join(filter(None, [clean(note.get("title") or ""), clean(note.get("body") or "")])) or "notification"
        short = f"{text[:24]}…" if len(text) > 25 else text
        return [[[(f"{BELL} {text}", "")], [(f"{BELL} {short}", "")], [(BELL, "")]]]
    if alerts.get("bell"):
        return [[[(f"{BELL} bell", "")], [(BELL, "")]]]
    return []


def alert_tone(alerts, record):
    """The tone the name's block takes while alerts wait to be seen."""
    if not alerts:
        return None
    if alerts.get("status") and record and record.get("state") in ("blocked", "error"):
        return "red"
    if alerts.get("notification") or alerts.get("bell"):
        return "purple"
    return "green"


def informative(title, name, cwd):
    """Whether a terminal title says more than the program and directory do."""
    lowered = title.lower().strip()
    if not lowered:
        return False
    base = os.path.basename(cwd.rstrip("/")).lower()
    words = (name or "").lower().split()
    return not (words and words[0] in lowered or lowered in (base, cwd.lower()) or lowered.startswith("~"))


def understand(process, report):
    """What the reports say about the tool: its name, the most pressing report
    its program made, and the report timing a command started from a shell."""
    records = [r for r in as_list(report.get("records")) if isinstance(r, dict)]
    fg = process.get("foreground") or process.get("child") or {}
    launched = launcher_report(process, records)
    name = clean(launched["title"]).strip() if launched else program(fg)
    own = own_records(process, records)
    return name, headline(own), None if own else launched


def segments(s, now):
    """The strip's segments as (priority, block, variants), and the tones
    blocks take, as {block: tone}.

    s holds what the strip knows: its label, the tool's process and reports,
    Git status, the measure of a file manager's directory, and the prompt's
    look. now is the time, in seconds since the epoch, that a command's
    running time ends."""
    process, report, look = s.get("process") or {}, s.get("report") or {}, s.get("look") or LOOK
    fg = process.get("foreground") or process.get("child") or {}
    alerts = report.get("alerts") if isinstance(report.get("alerts"), dict) else {}
    named, record, timed = understand(process, report)
    name, cwd = named or s["label"], s.get("browser_cwd") or fg.get("cwd", "")
    tones = {"identity": alert_tone(alerts, record)}
    out = [(100, "identity", [[(name, BOLD)]] + ([[(name.split()[0], BOLD)]] if " " in name else []))]
    out += [(95, "identity", segment) for segment in alert_segments(alerts)]
    status, tones["activity"] = status_segment(record, bool(alerts.get("status")))
    if status:
        out.append((90, "activity", status))
    if process.get("last_exit") is not None:
        code = process["last_exit"]["exit_code"]
        out.append((92, "activity", [[(f"exited {code}", "")]]))
        tones["activity"] = tones["activity"] or ("red" if code else None)
    progress = report.get("progress")
    if isinstance(progress, dict) and not (record and record.get("progress") is not None):
        state = progress.get("state")
        text = {"set": f"{progress.get('progress', 0)}%", "indeterminate": "busy",
                "pause": "paused", "error": "failed"}.get(state)
        if text:
            out.append((85, "activity", [[(text, "")]]))
            tones["activity"] = tones["activity"] or ("red" if state == "error" else None)
    found = sorted({p.get("port") for p in as_list(report.get("ports")) if isinstance(p, dict) and p.get("port")})
    if found:
        listed = " ".join(f":{port}" for port in found[:3]) + (f" +{len(found) - 3}" if len(found) > 3 else "")
        out.append((80, "activity", [[(listed, "")], [(f":{found[0]}", "")]]))
    started = reported_at(timed) if timed else None
    if started is not None and now - started >= 10:
        out.append((40, "activity", [[(duration(now - started), "")]]))
    if cwd:
        root = (s.get("git") or {}).get("root")
        home = os.path.expanduser("~") if s.get("browser_cwd") else process.get("home", "")
        out.append((50, "directory", [[(path, "")] for path in short_path(cwd, home, root, look)]))
    directory = directory_segment(s.get("directory"))
    if directory:
        out.append((70, "directory", directory))
    git = git_segment(s.get("git"), look["branch_symbol"])
    if git:
        out.append((60, "git", git))
    detail = ": ".join(filter(None, [(record or {}).get("title"), (record or {}).get("msg")]))
    title = report.get("title") or {}
    if not detail and isinstance(title, dict) and (title.get("owner") or {}).get("pid") == fg.get("pid") \
            and informative(title.get("title") or "", named, cwd):
        detail = title["title"]
    if detail:
        detail = clean(detail).strip()
        out.append((55, "details", [[(detail, "")]] + ([[(detail[:23] + "…", "")]] if len(detail) > 24 else [])))
    return out, {block: tone for block, tone in tones.items() if tone}


def arrange(chosen):
    """The chosen (block, spans) grouped into blocks, in the prompt's order."""
    return [(block, [spans for b, spans in chosen if b == block]) for block in BLOCKS
            if any(b == block for b, _ in chosen)]


def line_width(chosen):
    """Columns used: each block's padding, content and separator."""
    return sum(3 + sum(span_width(spans) for spans in contents) + width(GAP) * (len(contents) - 1)
               for _, contents in arrange(chosen))


def fit(parts, room):
    """Choose a variant for each segment, or leave it out, to fit room columns."""
    chosen = [0] * len(parts)
    kept = [True] * len(parts)
    def total():
        return line_width([(parts[i][1], parts[i][2][chosen[i]]) for i in range(len(parts)) if kept[i]])
    # Least important first, each shortens and then goes before the next is touched.
    for i in sorted(range(len(parts)), key=lambda i: (parts[i][0], -i)):
        while total() > room and chosen[i] + 1 < len(parts[i][2]):
            chosen[i] += 1
        if total() > room and parts[i][0] < 100:
            kept[i] = False
        if total() <= room:
            break
    return [(parts[i][1], parts[i][2][chosen[i]]) for i in range(len(parts)) if kept[i]]


def cut(spans, columns):
    """Spans holding at most columns cells, the last cut with an ellipsis."""
    if span_width(spans) <= columns:
        return spans
    out, used = [], 0
    for text, attributes in spans:
        piece = ""
        for c in text:
            if used + width(c) > columns - 1:
                break
            piece, used = piece + c, used + width(c)
        out.append((piece, attributes))
    return out + [("…", "")]


def render(parts, tones, columns, look=LOOK):
    """One line, columns cells wide: the blocks, then the fill."""
    room = max(4, columns)
    blocks = arrange(fit(parts, room))
    if line_width([(b, spans) for b, contents in blocks for spans in contents]) > room:
        # Only the name is left, and it is too long: cut it.
        blocks = [(blocks[0][0], [cut(blocks[0][1][0], room - 3)])]
    colors = [(look[block][0], look[tones[block]] if tones.get(block) else look[block][1]) for block, _ in blocks]
    out = RESET
    for i, (_, contents) in enumerate(blocks):
        fg, bg = colors[i]
        text = GAP.join("".join(f"\x1b[{a}m{t}\x1b[22m" if a else t for t, a in spans) for spans in contents)
        out += f"\x1b[0;{fg};{bg}m {text} "
        after = colors[i + 1][1] if i + 1 < len(blocks) else look["fill"]
        out += f"\x1b[0;{as_foreground(bg)};{after}m{SEPARATOR}"
    used = line_width([(b, spans) for b, contents in blocks for spans in contents])
    return out + f"\x1b[0;{look['fill']}m" + " " * max(0, columns - used) + RESET


def main():
    sid, live, label = sys.argv[1:]
    own = os.environ.get("REX_BLOCK", "")
    watcher = None

    def watch():
        proc = subprocess.Popen([*REX, "do", "-s", sid, "-", "--args", json.dumps({"own": own, "live": live})],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        proc.stdin.write(WATCH.encode())
        proc.stdin.close()
        return proc

    def act(name, args):
        """Run a workspace action (config/rex/init.lua) from this strip."""
        config = os.environ.get("REX_WORKSPACE_CONFIG")
        action = [config, "--action", name] if config else [name]
        try:
            subprocess.run([*REX, "do", "-s", sid, "-b", own, *action, "--args", json.dumps(args)],
                           stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=10)
        except (OSError, subprocess.TimeoutExpired):
            pass

    def cleanup(*_):
        try:
            if watcher:
                watcher.terminate()
            # Closing a summary closes the tool it hid.
            subprocess.run([*REX, "do", "-s", sid, "-", "--args", json.dumps({"live": live})],
                           input=CLOSE_DETACHED, capture_output=True, text=True, timeout=3)
        except Exception:
            pass
        sys.exit(0)

    for sig in [signal.SIGTERM, signal.SIGHUP, signal.SIGINT]:
        signal.signal(sig, cleanup)
    # A resize, or a directory measured in its thread, wakes the loop to redraw.
    wake_r, wake_w = os.pipe()
    for fd in (wake_r, wake_w):
        os.set_blocking(fd, False)
    signal.set_wakeup_fd(wake_w)
    signal.signal(signal.SIGWINCH, lambda *_: None)

    pending = b""
    visible = focused = attached = False
    fit_to, fit_at = None, None
    process, report, git, read_at = {}, {}, None, None
    browser_cwd = None
    look = prompt_look()
    directory, browsing = Directory(wake_w), False
    # The fill is the terminal's background too, so the pane's padding above
    # and below the row can take it (fill_with_program_colors).
    if background := as_hex(look["fill"]):
        sys.stdout.write(f"\x1b]11;{background}\x1b\\")

    def foreground():
        """The tool's foreground process, or its shell when nothing runs in front."""
        return process.get("foreground") or process.get("child") or {}

    def current_directory():
        return browser_cwd or foreground().get("cwd", "")

    def draw():
        state = {"label": label, "process": process, "report": report, "git": git, "look": look,
                 "browser_cwd": browser_cwd, "directory": directory.measure if browsing else None}
        parts, tones = segments(state, time.time())
        columns = shutil.get_terminal_size((80, 1)).columns
        # No newline or wrapping: one summary line, regardless of pane height.
        sys.stdout.write('\x1b[?25l\x1b[?7l\x1b[H\x1b[2J' + render(parts, tones, columns, look))
        sys.stdout.flush()

    while True:
        if watcher is None:
            try:
                watcher, pending = watch(), b""
            except OSError:
                time.sleep(2)
                continue
        polling = visible and attached and read_at is not None
        deadlines = [t for t in (read_at + REFRESH if polling else None, fit_at) if t is not None]
        timeout = max(0.0, min(deadlines) - time.monotonic()) if deadlines else None
        ready, _, _ = select.select([watcher.stdout, wake_r], [], [], timeout)
        dirty = refresh = False
        if wake_r in ready:
            os.read(wake_r, 512)
            dirty = True
        if watcher.stdout in ready:
            chunk = os.read(watcher.stdout.fileno(), 65536)
            if not chunk:
                watcher.wait()
                watcher = None
                time.sleep(2)  # The server went away; watch again once it is back.
                continue
            *lines, pending = (pending + chunk).split(b"\n")
            for line in lines:
                try:
                    message = json.loads(line)
                except ValueError:
                    continue
                if message.get("destroyed"):
                    sys.exit(0)
                # Something focused the strip while it showed, a click say. A strip
                # that replaces the focused tool, as when a key shrinks it, appears
                # with focus and stays a strip until the next key grows it.
                if message["focused"] and not focused and visible:
                    act("code_tool_expand", {"if_focused": True})
                # A layout edit and the panes' new sizes arrive apart, so a
                # height must last before the strips are fitted to it.
                if "fit" in message:
                    fit_to = refit(message["fit"])
                    fit_at = time.monotonic() + FIT_SETTLE if fit_to else None
                # Appearing, or an app attaching again, shows the strip anew.
                refresh |= (message["visible"] and not visible
                            or message["attached"] and not attached)
                visible, focused, attached = message["visible"], message["focused"], message["attached"]
                if "report" in message:
                    report, dirty = message["report"] or {}, True
                if "process" in message:
                    process, refresh = message["process"] or {}, True
                    browsing = (program(foreground()) or "") in FILE_MANAGERS
                if "browser_pwd" in message:
                    pwd = message["browser_pwd"]
                    # The browser may not have started before it was collapsed.
                    # Its strip starts in the workspace's initial directory.
                    browser_cwd = unquote(urlsplit(pwd).path) if pwd.startswith("file://") else pwd
                    browser_cwd = browser_cwd or os.getcwd()
                    browsing, refresh = True, True
                if "process" in message or "browser_pwd" in message:
                    # Follow the tool, so a new tab opened from here starts there too.
                    try:
                        if cwd := current_directory():
                            os.chdir(cwd)
                    except OSError:
                        pass
        if not visible:
            fit_at = None
            continue
        if fit_at is not None and time.monotonic() >= fit_at:
            fit_at = None
            act("workspace_fit", {"strip": fit_to})
        try:
            due = read_at is not None and time.monotonic() >= read_at + REFRESH
            if refresh or (attached and due):
                cwd, read_at = current_directory(), time.monotonic()  # A failed read waits too.
                git, read_at = git_status(cwd, GIT_FRESH if refresh else REFRESH) if cwd else (None, None)
                if cwd and browsing:
                    directory.refresh(cwd)
                dirty = True
            if dirty:
                draw()
        except (OSError, ValueError, subprocess.TimeoutExpired):
            pass


if __name__ == "__main__":
    main()
