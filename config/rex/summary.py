#!/usr/bin/env python3
"""Render a live, single-line summary for a detached Rex tool terminal.

Rex events drive redraws: the tool's directory or program changing, this
summary being placed again, the tool closing. Git status is the one thing Rex
cannot report, so it is re-read on a timer, and only while the summary shows.
A hidden summary does no work at all.
"""
import json, os, select, shutil, signal, subprocess, sys, time, unicodedata

GIT_INTERVAL = 5  # seconds between Git refreshes while visible
REX = ["rex", "--autostart=false"]
sid, live, label = sys.argv[1:]
own = os.environ.get("REX_BLOCK", "")


def api(method, **args):
    args["session_id"] = sid
    p = subprocess.run([*REX, "api", "call", method, json.dumps(args)],
                       capture_output=True, text=True, timeout=3)
    return json.loads(p.stdout) if p.returncode == 0 else None


def placements():
    """Block placements by ID, or None when Rex could not be asked."""
    reply = api("session.list_blocks")
    return reply and {b["block_id"]: b["placement"] for b in reply.get("blocks", [])}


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


def draw(process, git):
    fg = process.get("foreground") or process.get("child") or {}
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


def subscribe():
    events = subprocess.Popen([*REX, "events", "-s", sid, "--json"],
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    # The stream's first event is its own connection: from then on no change
    # can slip between subscribing and the state read that follows.
    select.select([events.stdout], [], [], 3)
    return events


events = None


def cleanup(*_):
    try:
        if events:
            events.terminate()
        if (placements() or {}).get(live) == "detached":
            api("block.close", block_id=live)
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
view_changed = tool_changed = True
visible, dirty, process, git, git_due = False, False, {}, [], 0.0
while True:
    if events is None or events.poll() is not None:
        try:
            events, pending = subscribe(), b""
        except OSError:
            time.sleep(2)
            continue
        view_changed = tool_changed = True
    try:
        if view_changed:
            blocks = placements()
            if blocks is not None:
                if live not in blocks:
                    api("block.close", block_id=own)
                was_visible, visible = visible, blocks.get(own) == "placed"
                tool_changed |= visible and not was_visible
        if visible and tool_changed:
            process = api("com.superlogical.terminal.process", block_id=live, args={}) or {}
            git_due = 0.0
        if visible and time.monotonic() >= git_due:
            git_due, dirty = time.monotonic() + GIT_INTERVAL, True
            cwd = (process.get("foreground") or process.get("child") or {}).get("cwd", "")
            git = git_parts(cwd) if cwd else []
            # Follow the tool, so a new tab opened from here starts there too.
            if cwd:
                os.chdir(cwd)
        if visible and dirty:
            draw(process, git)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass
    view_changed = tool_changed = dirty = False

    timeout = max(0.0, git_due - time.monotonic()) if visible else None
    ready, _, _ = select.select([events.stdout, wake_r], [], [], timeout)
    if wake_r in ready:
        os.read(wake_r, 512)
        dirty = True
    if events.stdout not in ready:
        continue
    chunk = os.read(events.stdout.fileno(), 65536)
    if not chunk:
        events.wait()
        time.sleep(2)  # The server went away; resubscribe once it is back.
        continue
    *lines, pending = (pending + chunk).split(b"\n")
    for line in lines:
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if event.get("type") == "session_destroyed":
            sys.exit(0)
        inner = event.get("payload", {}).get("event", {})
        kind, payload = inner.get("type"), inner.get("payload") or {}
        if kind == "session_view_changed":
            view_changed = True
        elif kind == "block_closed" and payload.get("block_id") == live:
            view_changed = True
        elif (kind == "block_event" and payload.get("block_id") == live
                and payload.get("name") in ("process_changed", "child_exited")):
            tool_changed = True
