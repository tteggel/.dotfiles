#!/usr/bin/env python3
"""Render a live, single-line summary for a detached Rex tool terminal.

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

Git status and directory contents are the things Rex cannot report, so they
are re-read on a timer while the strip is on screen and an app is attached.
Strips showing one repository share each Git read; a file manager's
directory is measured in a thread with a time budget. Off screen, a strip
starts nothing, and in a background tab it waits for a tab switch rather
than reading every view change.
"""
import datetime, fcntl, hashlib, json, os, re, select, shutil, signal, stat, subprocess, sys, threading, time, tomllib, unicodedata

REFRESH = 5       # seconds between Git and directory reads while on screen
GIT_FRESH = 1     # a Git read this recent also serves a strip that just appeared
SIZE_TTL = 30     # seconds a directory's size is reused
SIZE_BUDGET = .5  # seconds a size may take; slower ones show as a lower bound
REX = ["rex", "--autostart=false"]
CACHE = os.path.join(os.environ["XDG_RUNTIME_DIR"], "rex-summary") if os.environ.get("XDG_RUNTIME_DIR") else None
GIT_STATUS = ["status", "--porcelain=v2", "--branch", "--show-stash"]

# Runs inside `rex do`: one connection hears the events and answers the
# queries, so nothing here starts a process. Writes one JSON line per change.
WATCH = r'''
local own, live, terminal = rex.args.own, rex.args.live, "com.superlogical.terminal"
local view_stale, clients_stale, process_stale, report_stale = true, true, true, true
local visible, focused, attached, tool_seen, apps, sent = false, false, false, false, {}, {}
local background, quiet, deadline, loaded = false, nil, nil, false
-- What the tool reported. Events keep it current while the strip is hidden,
-- so an alert raised in a background tab is still there when it shows.
local records, title, ports, progress, alerts = {}, nil, nil, nil, {}

local function emit(message)
  io.write(rex.json.encode(message), "\n")
  io.stdout:flush()
end

local function close_own()
  rex.call("block.close", { session_id = rex.session_id, block_id = own })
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
  if visible and process_stale then
    local process = rex.block.call(terminal, "process", { block_id = live })
    if process then process_stale, message.process, changed = false, process, true end
  end
  if visible and not loaded then load() end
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
local function view_changed() view_stale = true; soon() end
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
    """Directories and files in path, leaving out hidden ones, as Yazi does."""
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


# Drawing. A segment is a priority and its variants, longest first, each a
# list of (text, SGR) spans. Too wide a line shortens, then leaves out, the
# least important segment, then the next, and cuts what is left.

RESET = "\x1b[0m"
BOLD, DIM, RED, GREEN, YELLOW, BLUE, MAGENTA, CYAN = "1", "2", "31", "32", "33", "34", "35", "36"
BRANCH, BELL = "", ""
GAP = "  "


def width(text):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 1 for c in text)


def span_width(spans):
    return sum(width(text) for text, _ in spans)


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


# Directories show as the Starship prompt's directory module shows them, with
# its settings from starship.toml, or Starship's defaults without one.
PROMPT = {"truncation_length": 3, "truncate_to_repo": True, "truncation_symbol": "",
          "home_symbol": "~", "substitutions": {}}


def prompt_settings():
    path = os.environ.get("STARSHIP_CONFIG") or os.path.expanduser("~/.config/starship.toml")
    try:
        with open(path, "rb") as f:
            directory = tomllib.load(f).get("directory", {})
    except (OSError, ValueError):
        directory = {}
    return {key: directory.get(key, default) for key, default in PROMPT.items()}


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
    state = record.get("state") if record else None
    progress = record.get("progress") if record else None
    if state == "working":
        text, color = "● working", YELLOW
    elif state == "blocked":
        text, color = "▲ " + WAITING.get(record.get("kind"), "blocked"), RED
    elif state == "error":
        text, color = "✗ error", RED
    elif state == "done":
        text, color = "✓ done", GREEN
    elif alerted:
        text, color = "✓ finished", GREEN
    else:
        return None
    if progress is not None:
        text += f" {progress}%"
    sgr = f"{BOLD};{color}" if alerted else color
    return [[(text, sgr)], [(text[0], sgr)]]


def git_segment(info):
    if info is None:
        return None
    head = [(f"{BRANCH} {info['branch'] or '@' + (info['oid'] or 'initial')}", MAGENTA)]
    if info.get("operation"):
        head.append((" " + info["operation"], f"{BOLD};{RED}"))
    marks = [(f"⇡{info['ahead']}", CYAN, info["ahead"]), (f"⇣{info['behind']}", CYAN, info["behind"]),
             (f"={info['conflicts']}", RED, info["conflicts"]), (f"+{info['staged']}", GREEN, info["staged"]),
             (f"!{info['modified']}", YELLOW, info["modified"]), (f"?{info['untracked']}", DIM, info["untracked"]),
             (f"${info['stash']}", DIM, info["stash"])]
    full = head + [(" " + text, sgr) for text, sgr, count in marks if count]
    return [full, head] if full != head else [head]


def directory_segment(measure):
    if not measure:
        return None
    dirs, files = measure["dirs"], measure["files"]
    counts = f"{dirs} dir{'s' * (dirs != 1)}, {files} file{'s' * (files != 1)}"
    if measure.get("size") is None:
        return [[(counts, DIM)]]
    size = ("" if measure.get("complete") else "≥") + human_size(measure["size"])
    return [[(f"{counts}, {size}", DIM)], [(size, DIM)]]


def alert_segments(alerts):
    """The unseen alerts' own text; a status alert brightens the status instead."""
    note, style = alerts.get("notification"), f"{BOLD};{YELLOW}"
    if isinstance(note, dict):
        text = ": ".join(filter(None, [clean(note.get("title") or ""), clean(note.get("body") or "")])) or "notification"
        short = f"{text[:24]}…" if len(text) > 25 else text
        return [[[(f"{BELL} {text}", style)], [(f"{BELL} {short}", style)], [(BELL, style)]]]
    if alerts.get("bell"):
        return [[[(f"{BELL} bell", style)], [(BELL, style)]]]
    return []


def alert_color(alerts, record):
    if not alerts:
        return None
    if alerts.get("status") and record and record.get("state") in ("blocked", "error"):
        return RED
    if alerts.get("notification") or alerts.get("bell"):
        return YELLOW
    return GREEN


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
    """The strip's segments, left to right, as (priority, variants) pairs.

    s holds what the strip knows: its label, the tool's process and reports,
    Git status, and the measure of a file manager's directory. now is the
    time, in seconds since the epoch, that a command's running time ends."""
    process, report = s.get("process") or {}, s.get("report") or {}
    fg = process.get("foreground") or process.get("child") or {}
    alerts = report.get("alerts") if isinstance(report.get("alerts"), dict) else {}
    named, record, timed = understand(process, report)
    name, cwd = named or s["label"], fg.get("cwd", "")
    out = [(100, [[(name, BOLD)]] + ([[(name.split()[0], BOLD)]] if " " in name else []))]
    out += [(95, segment) for segment in alert_segments(alerts)]
    status = status_segment(record, bool(alerts.get("status")))
    if status:
        out.append((90, status))
    detail = ": ".join(filter(None, [(record or {}).get("title"), (record or {}).get("msg")]))
    title = report.get("title") or {}
    if not detail and isinstance(title, dict) and (title.get("owner") or {}).get("pid") == fg.get("pid") \
            and informative(title.get("title") or "", named, cwd):
        detail = title["title"]
    if detail:
        detail = clean(detail).strip()
        out.append((55, [[(detail, "")]] + ([[(detail[:23] + "…", "")]] if len(detail) > 24 else [])))
    progress = report.get("progress")
    if isinstance(progress, dict) and not (record and record.get("progress") is not None):
        state = progress.get("state")
        text = {"set": f"{progress.get('progress', 0)}%", "indeterminate": "busy",
                "pause": "paused", "error": "failed"}.get(state)
        if text:
            out.append((85, [[(text, RED if state == "error" else YELLOW)]]))
    found = sorted({p.get("port") for p in as_list(report.get("ports")) if isinstance(p, dict) and p.get("port")})
    if found:
        listed = " ".join(f":{port}" for port in found[:3]) + (f" +{len(found) - 3}" if len(found) > 3 else "")
        out.append((80, [[(listed, CYAN)], [(f":{found[0]}", CYAN)]]))
    started = reported_at(timed) if timed else None
    if started is not None and now - started >= 10:
        out.append((40, [[(duration(now - started), DIM)]]))
    if process.get("last_exit") is not None:
        code = process["last_exit"]["exit_code"]
        out.append((92, [[(f"exited {code}", RED if code else DIM)]]))
    if cwd:
        root = (s.get("git") or {}).get("root")
        paths = short_path(cwd, process.get("home", ""), root, s.get("prompt") or PROMPT)
        out.append((50, [[(path, BLUE)] for path in paths]))
    directory = directory_segment(s.get("directory"))
    if directory:
        out.append((70, directory))
    git = git_segment(s.get("git"))
    if git:
        out.append((60, git))
    return out


def fit(parts, room):
    """Choose a variant for each segment, or leave it out, to fit room columns."""
    chosen = [0] * len(parts)
    kept = [True] * len(parts)
    def total():
        used = [span_width(parts[i][1][chosen[i]]) for i in range(len(parts)) if kept[i]]
        return sum(used) + width(GAP) * max(0, len(used) - 1)
    # Least important first, each shortens and then goes before the next is touched.
    for i in sorted(range(len(parts)), key=lambda i: (parts[i][0], -i)):
        while total() > room and chosen[i] + 1 < len(parts[i][1]):
            chosen[i] += 1
        if total() > room and parts[i][0] < 100:
            kept[i] = False
        if total() <= room:
            break
    return [parts[i][1][chosen[i]] for i in range(len(parts)) if kept[i]]


def render(parts, columns, mark=None):
    """One line of at most columns - 1 cells: an alert mark, then the segments."""
    room = max(1, columns - 1)
    line = [("● " if mark else "  ", mark or "")]
    for k, spans in enumerate(fit(parts, room - 2)):
        if k:
            line.append((GAP, ""))
        line.extend(spans)
    out, used = [], 0
    for text, sgr in line:
        piece = ""
        for c in text:
            if used + width(c) > room:
                break
            piece, used = piece + c, used + width(c)
        if piece:
            out.append(f"\x1b[{sgr}m{piece}{RESET}" if sgr else piece)
    return "".join(out)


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

    def expand():
        """Expand this strip's tool, as its key does, if the strip still has focus."""
        config = os.environ.get("REX_WORKSPACE_CONFIG")
        action = [config, "--action", "code_tool_expand"] if config else ["code_tool_expand"]
        subprocess.run([*REX, "do", "-s", sid, "-b", own, *action, "--args", '{"if_focused": true}'],
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                       timeout=10)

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
    process, report, git, read_at = {}, {}, None, None
    prompt = prompt_settings()
    directory, browsing = Directory(wake_w), False

    def foreground():
        """The tool's foreground process, or its shell when nothing runs in front."""
        return process.get("foreground") or process.get("child") or {}

    def draw():
        state = {"label": label, "process": process, "report": report, "git": git, "prompt": prompt,
                 "directory": directory.measure if browsing else None}
        alerts = report.get("alerts") if isinstance(report.get("alerts"), dict) else {}
        mark = alert_color(alerts, understand(process, report)[1])
        columns = shutil.get_terminal_size((80, 1)).columns
        # No newline or wrapping: one summary line, regardless of pane height.
        sys.stdout.write('\x1b[?25l\x1b[?7l\x1b[H\x1b[2J' + render(segments(state, time.time()), columns, mark))
        sys.stdout.flush()

    while True:
        if watcher is None:
            try:
                watcher, pending = watch(), b""
            except OSError:
                time.sleep(2)
                continue
        polling = visible and attached and read_at is not None
        timeout = max(0.0, read_at + REFRESH - time.monotonic()) if polling else None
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
                if "report" in message:
                    report, dirty = message["report"] or {}, True
                if "process" in message:
                    process, refresh = message["process"] or {}, True
                    browsing = (program(foreground()) or "") in FILE_MANAGERS
                    # Follow the tool, so a new tab opened from here starts there too.
                    try:
                        if cwd := foreground().get("cwd"):
                            os.chdir(cwd)
                    except OSError:
                        pass
        if not visible:
            continue
        try:
            due = read_at is not None and time.monotonic() >= read_at + REFRESH
            if refresh or (attached and due):
                cwd, read_at = foreground().get("cwd", ""), time.monotonic()  # A failed read waits too.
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
