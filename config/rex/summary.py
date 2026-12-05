#!/usr/bin/env python3
"""Render a live, single-line summary for a detached Rex tool terminal.

One long-lived `rex do` script (WATCH) holds this strip's connection to Rex.
It hears the session's events, lets each burst settle, asks Rex what changed
over that same connection, and reports only what this strip shows: whether it
is on screen (in the active tab), whether it has focus, whether a Rex app is
attached, and the tool's process. A strip already on screen that gains focus,
as from a click, expands its tool. Git status is the one thing Rex cannot report, so it is re-read
on a timer while the strip is on screen and an app is attached, and strips
showing one repository share each read. Off screen, a strip starts nothing,
and in a background tab it waits for a tab switch rather than reading every
view change.
"""
import fcntl, hashlib, json, os, select, shutil, signal, subprocess, sys, time, unicodedata

GIT_INTERVAL = 5  # seconds between Git refreshes while on screen
GIT_FRESH = 1     # a Git read this recent also serves a strip that just appeared
REX = ["rex", "--autostart=false"]
CACHE = os.path.join(os.environ["XDG_RUNTIME_DIR"], "rex-summary") if os.environ.get("XDG_RUNTIME_DIR") else None
sid, live, label = sys.argv[1:]
own = os.environ.get("REX_BLOCK", "")

# Runs inside `rex do`: one connection hears the events and answers the
# queries, so nothing here starts a process. Writes one JSON line per change.
WATCH = r'''
local own, live, terminal = rex.args.own, rex.args.live, "com.superlogical.terminal"
local view_stale, clients_stale, process_stale = true, true, true
local visible, focused, attached, apps, sent = false, false, false, {}, {}
local background, quiet, deadline = false, nil, nil

local function emit(message)
  io.write(rex.json.encode(message), "\n")
  io.stdout:flush()
end

local function close_own()
  rex.call("block.close", { session_id = rex.session_id, block_id = own })
end

-- In the session's active window and not behind a zoomed pane, and whether
-- it has that window's focus. Inactive windows are tabs in the background:
-- their blocks are placed but unseen, and background records that this
-- strip is in one.
local function on_screen()
  local view = rex.session.view{}
  if not view then return nil end
  background = false
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == own then
          local zoomed = window.tiled_zoomed_block_id
          background = window.window_id ~= view.active_window_id
          if background or zoomed and zoomed ~= own then return false, false end
          return true, window.focused_block_id == own
        end
      end
    end
  end
  return false, false
end

local function flush()
  if quiet then quiet:cancel() end
  if deadline then deadline:cancel() end
  quiet, deadline = nil, nil
  if view_stale then
    local shown, has_focus = on_screen()
    if shown ~= nil then view_stale, visible, focused = false, shown, has_focus end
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
  local message = { visible = visible, focused = focused, attached = attached }
  local changed = visible ~= sent.visible or focused ~= sent.focused or attached ~= sent.attached
  if visible and process_stale then
    local process = rex.block.call(terminal, "process", { block_id = live })
    if process then process_stale, message.process, changed = false, process, true end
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
local function view_changed() view_stale = true; soon() end
rex.on("session_view_changed", function() if not background then view_changed() end end)
rex.on("active_window_changed", view_changed)

local function tool_changed(_, ev)
  if ev.block_id == live then
    process_stale = true
    if visible then soon() end
  end
end
rex.on("terminal.process_changed", tool_changed)
rex.on("terminal.child_exited", tool_changed)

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
  present = present or block.block_id == live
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


def watch():
    proc = subprocess.Popen([*REX, "do", "-s", sid, "-", "--args", json.dumps({"own": own, "live": live})],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    proc.stdin.write(WATCH.encode())
    proc.stdin.close()
    return proc


def expand():
    """Expand this strip's tool, as its key does, if the strip still has focus."""
    config = os.environ.get("REX_WORKSPACE_CONFIG")
    action = [config, "--action", "code_tool_expand"] if config else ["code_tool_expand"]
    subprocess.run([*REX, "do", "-s", sid, "-b", own, *action, "--args", '{"if_focused": true}'],
                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                   timeout=10)


def clean(text):
    return ''.join(c if not unicodedata.category(c).startswith('C') else ' ' for c in text)


def git_parts(cwd):
    g = subprocess.run(["git", "--no-optional-locks", "-C", cwd, "status", "--porcelain=v1", "--branch"],
                       capture_output=True, text=True, timeout=2)
    lines = g.stdout.splitlines()
    if g.returncode != 0 or not lines or not lines[0].startswith('## '):
        return []
    branch = lines[0][3:]
    for prefix in ['No commits yet on ', 'Initial commit on ']:
        branch = branch.removeprefix(prefix)
    return [branch, str(len(lines) - 1) + ' changed']


def repo_root(cwd):
    while not os.path.exists(os.path.join(cwd, '.git')):
        parent = os.path.dirname(cwd)
        if parent == cwd:
            return None
        cwd = parent
    return cwd


def git_status(cwd, max_age):
    """Branch and change count, and when they were read.

    Strips showing the same repository share one read: a read younger than
    max_age is reused, and the lock lets one strip run Git while the others
    wait for its answer. Outside a repository no Git runs at all.
    """
    root = repo_root(cwd)
    if root is None:
        return [], time.monotonic()
    if CACHE is None:
        return git_parts(root), time.monotonic()
    os.makedirs(CACHE, mode=0o700, exist_ok=True)
    path = os.path.join(CACHE, hashlib.sha256(root.encode()).hexdigest()[:32])
    with open(os.open(path, os.O_RDWR | os.O_CREAT, 0o600), "r+") as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        try:
            read_at, parts = json.load(f)
            if 0 <= time.monotonic() - read_at < max_age:
                return parts, read_at
        except (ValueError, TypeError):
            pass
        parts, read_at = git_parts(root), time.monotonic()
        f.seek(0)
        f.truncate()
        json.dump([read_at, parts], f)
        return parts, read_at


def foreground():
    """The tool's foreground process, or its shell when nothing runs in front."""
    return process.get("foreground") or process.get("child") or {}


def draw():
    fg = foreground()
    cwd, home = fg.get("cwd", ""), process.get("home", "")
    shown = '~' + cwd[len(home):] if home and (cwd == home or cwd.startswith(home + '/')) else cwd
    width = shutil.get_terminal_size((80, 1)).columns
    # Leave room for branch and status even in a narrow column.
    if len(shown) > max(18, width // 3):
        shown = '…/' + os.path.basename(cwd.rstrip('/'))
    parts = [label, shown]
    if process.get("last_exit") is not None:
        parts.append('exited ' + str(process["last_exit"]["exit_code"]))
    parts += git
    parts.append(fg.get("name"))
    text = clean('  |  '.join(filter(None, parts)))
    # No newline or wrapping: one summary line, regardless of pane height.
    sys.stdout.write('\x1b[?25l\x1b[?7l\x1b[H\x1b[2J' + text[:max(1, width - 1)])
    sys.stdout.flush()


watcher = None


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
# A resize wakes the loop to redraw at the new width.
wake_r, wake_w = os.pipe()
for fd in (wake_r, wake_w):
    os.set_blocking(fd, False)
signal.set_wakeup_fd(wake_w)
signal.signal(signal.SIGWINCH, lambda *_: None)

pending = b""
visible = focused = attached = False
process, git, git_at = {}, [], None
while True:
    if watcher is None:
        try:
            watcher, pending = watch(), b""
        except OSError:
            time.sleep(2)
            continue
    polling = visible and attached and git_at is not None
    timeout = max(0.0, git_at + GIT_INTERVAL - time.monotonic()) if polling else None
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
                try:
                    expand()
                except (OSError, subprocess.TimeoutExpired):
                    pass
            # Appearing, or an app attaching again, shows the strip anew.
            refresh |= (message["visible"] and not visible
                        or message["attached"] and not attached)
            visible, focused, attached = message["visible"], message["focused"], message["attached"]
            if "process" in message:
                process, refresh = message["process"] or {}, True
                # Follow the tool, so a new tab opened from here starts there too.
                try:
                    if cwd := foreground().get("cwd"):
                        os.chdir(cwd)
                except OSError:
                    pass
    if not visible:
        continue
    try:
        due = git_at is not None and time.monotonic() >= git_at + GIT_INTERVAL
        if refresh or (attached and due):
            cwd, git_at = foreground().get("cwd", ""), time.monotonic()  # A failed read waits too.
            git, git_at = git_status(cwd, GIT_FRESH if refresh else GIT_INTERVAL) if cwd else ([], None)
            dirty = True
        if dirty:
            draw()
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass
