#!/usr/bin/env python3
"""Behavioral regressions against a running Rex server; only disposable sessions.

Run: python3 tests/rex-workspace.py
"""
import base64
import json
import os
import re
from pathlib import Path
import signal
import subprocess
import tempfile
import time
import unittest

CONFIG = Path(__file__).resolve().parents[1] / "config/rex/init.lua"
PROBE = "import os,tty;tty.setraw(0);print('LIVE TOOL READY\\r',flush=True)\nwhile True: os.read(0,4096)"
# Lua that collects the workspace config's actions into `actions`, by name.
LOAD_ACTIONS = '''local actions = {}
assert(loadfile(rex.args.config))(function(definition)
  actions[definition.name] = definition.run
end)
'''

# Lua that runs rex.args.steps, each {action, block_id, args}, and returns how
# many Rex requests, state loads and saves each step made.
COUNT_REQUESTS = '''local counts = {}
local function counting(name, fn)
  return function(...) counts[name] = (counts[name] or 0) + 1; return fn(...) end
end
for _, name in ipairs({ "view", "list_blocks", "focus_block", "focus_direction",
    "move_block", "detach_block", "resize_pane", "swap_blocks" }) do
  rex.session[name] = counting(name, rex.session[name])
end
local call = rex.call
rex.call = function(method, ...)
  counts[method] = (counts[method] or 0) + 1
  return call(method, ...)
end
-- Any read of a saved state file is a load; renaming one into place is a save.
local state, open, rename = os.getenv("REX_WORKSPACE_STATE") .. "/", io.open, os.rename
local function saved(path) return path:sub(1, #state) == state end
io.open = function(path, mode)
  if saved(path) and (mode or "r") == "r" then counts.load = (counts.load or 0) + 1 end
  return open(path, mode)
end
os.rename = function(from, to)
  if saved(to) then counts.save = (counts.save or 0) + 1 end
  return rename(from, to)
end
''' + LOAD_ACTIONS + '''local result = {}
for _, step in ipairs(rex.args.steps) do
  counts = {}
  actions[step.action]({ session_id = rex.session_id, block_id = step.block_id }, step.args)
  result[#result + 1] = counts
end
return result
'''


def rex(*args, env=None):
    # Tests target disposable sessions explicitly. An inherited terminal block
    # can make Rex resolve --block against the launcher's session instead.
    environment = dict(os.environ if env is None else env)
    environment.pop("REX_BLOCK", None)
    return json.loads(subprocess.check_output(["rex", *args], text=True, env=environment))


def api(method, **args):
    return rex("api", "call", method, json.dumps(args))


def pane(label, cwd="/tmp"):
    return {"block": {"flavor": "com.superlogical.terminal.shell", "label": label,
                      "options": {"shell": "none", "cwd": cwd,
                                  "command": ["python3", "-u", "-c", PROBE]}}}


def split(direction, ratio, before, after):
    return {"split": dict(direction=direction, ratio=ratio, before=before, after=after)}


def tree(node):
    if "block_id" in node:
        return node["block_id"]
    s = node["split"]
    return [s["direction"], s["ratio"], tree(s["before"]), tree(s["after"])]


def rects(node):
    if "block_id" in node:
        return {node["block_id"]: node["rect"]}
    return rects(node["split"]["before"]) | rects(node["split"]["after"])


def screen(sid, bid, **args):
    return api("com.superlogical.terminal.format", session_id=sid, block_id=bid, args=args)["content"]


def reaped_child_cpu(pid):
    """cutime + cstime: CPU used by every child the process has waited for."""
    fields = Path(f"/proc/{pid}/stat").read_text().rpartition(")")[2].split()
    return int(fields[13]) + int(fields[14])


def wait_for(fetch, done, message, tries=40):
    """Poll fetch() every 100 ms until done(value); return the value or fail."""
    for _ in range(tries):
        value = fetch()
        if done(value):
            return value
        time.sleep(.1)
    raise AssertionError(f"{message}: {value!r}")


class Workspace(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="rex-workspace-test-")
        self.env = dict(os.environ, REX_WORKSPACE_STATE=self.tmp.name + "/state",
                        REX_WORKSPACE_SUMMARY=str(CONFIG.with_name("summary.py")),
                        REX_WORKSPACE_CONFIG=str(CONFIG))
        self.repo = Path(self.tmp.name) / "repo"
        self.repo.mkdir()
        def tool(label):
            return pane(label, str(self.repo))
        layout = split("horizontal", .55,
                       split("vertical", .5, tool("Claude"), tool("Codex")),
                       split("vertical", .97, tool("Git"),
                             split("vertical", .5, tool("Yazi"), tool("zsh"))))
        result = api("session.create", label="rex-layout-regression",
                     initial_windows=[{"window_label": "disposable", "layout": layout}])
        self.sid = result["session_id"]
        self.ids = self.placed()
        self.pids = {label: self.process(bid)["child"]["pid"] for label, bid in self.ids.items()}
        # Git, Yazi and zsh form an accordion, recorded as the coding
        # workspace records its tools.
        state = Path(self.env["REX_WORKSPACE_STATE"])
        state.mkdir()
        members = {self.ids[label]: {"label": label, "acc": 1} for label in ["Git", "Yazi", "zsh"]}
        (state / f"{self.sid}.json").write_text(json.dumps({"windows": {self.window()["window_id"]: {
            "members": members, "last_accordion": 1, "history": []}}}))

    def tearDown(self):
        api("session.destroy", session_id=self.sid)
        self.tmp.cleanup()

    def window(self):
        return api("session.view", session_id=self.sid)["windows"][0]

    def placed(self, window=None):
        return {b["label"]: b["block_id"] for l in (window or self.window())["layers"] for b in l["blocks"]}

    def rects(self, window=None):
        return rects((window or self.window())["layers"][0]["layout"])

    def action(self, name, label="zsh", **args):
        bid = self.placed()[label]
        return rex("do", "-s", self.sid, "-b", bid, str(CONFIG), "--action", name,
                   "--args", json.dumps(args), "--json", env=self.env)

    def lua(self, source, **args):
        """Run Lua `source` in this session; rex.args.config is the config's path."""
        return rex("do", "-s", self.sid, "-e", source, "--args",
                   json.dumps({"config": str(CONFIG), **args}), "--json", env=self.env)

    def process(self, bid):
        return api("com.superlogical.terminal.process", session_id=self.sid, block_id=bid, args={})

    def fingerprint(self):
        return tree(self.window()["layers"][0]["layout"])

    def assert_round_trip(self, action, label, forward, back, steps=25):
        """`steps` forward actions, then as many back, restore every divider. A
        step that changes nothing round-trips too, so the first must change it."""
        before = self.fingerprint()
        self.action(action, label, **forward)
        self.assertNotEqual(self.fingerprint(), before, f"{action} {forward} on {label} changed nothing")
        for _ in range(steps - 1):
            self.action(action, label, **forward)
        for _ in range(steps):
            self.action(action, label, **back)
        self.assertEqual(self.fingerprint(), before,
                         "opposite steps must restore every original divider")

    def column(self):
        """The tool column top to bottom: (label, height, focused)."""
        window = self.window()
        labels = {b["block_id"]: b["label"] for l in window["layers"] for b in l["blocks"]}
        return [(labels[bid], round(rect[3], 6), bid == window["focused_block_id"])
                for bid, rect in sorted(self.rects(window).items(), key=lambda item: item[1][1])
                if rect[0] > .5]

    def describe(self, label="Claude"):
        """The workspace in the config's notation, read from `label`'s pane."""
        return self.action("workspace_describe", label)["layout"]

    def heights(self, *labels):
        window = self.window()
        r, placed = self.rects(window), self.placed(window)
        return [round(r[placed[label]][3], 6) for label in labels]

    def count_requests(self, steps):
        """Run actions in one connection, counting each step's requests."""
        return self.lua(COUNT_REQUESTS, steps=steps)

    def assert_within(self, steps, counts, limits):
        for step, used, most in zip(steps, counts, limits):
            for name, limit in most.items():
                with self.subTest(action=step["action"], request=name):
                    self.assertLessEqual(used.get(name, 0), limit)

    def assert_alive(self):
        for label, bid in self.ids.items():
            p = self.process(bid)
            self.assertEqual(p["child"]["pid"], self.pids[label])
            self.assertIsNone(p["last_exit"])

    def test_resize_round_trip_including_limits(self):
        self.action("code_tool_git", "Git")
        self.assert_round_trip("workspace_resize", "zsh", {"grow": True}, {"grow": False})
        self.assert_alive()

    def test_move_round_trip_at_edges(self):
        self.action("code_tool_git", "Git")
        for label, forward, back in [("Claude", "right", "left"),
                                     ("zsh", "up", "down"),
                                     ("Yazi", "left", "right")]:
            with self.subTest(label=label, forward=forward):
                self.assert_round_trip("workspace_move", label, {"direction": forward},
                                       {"direction": back}, steps=4)
        self.assert_alive()

    def test_collapsed_tools_have_summaries_and_keep_processes(self):
        self.action("code_tool_git", "Git")
        placed = self.placed()
        self.assertNotEqual(placed["Yazi"], self.ids["Yazi"],
                            "collapsed content should be replaced by a summary")
        self.assertNotEqual(placed["zsh"], self.ids["zsh"])
        for label in ["Yazi", "zsh"]:
            # The probe programs are named python.
            wait_for(lambda: screen(self.sid, placed[label]),
                     lambda content: "python" in content and self.repo.name in content,
                     f"{label} summary never displayed its program and directory")
        self.action("code_tool_yazi", "Git")
        self.assertEqual(self.placed()["Yazi"], self.ids["Yazi"])
        self.assert_alive()

    def test_strips_fit_one_text_row_of_the_screen(self):
        self.action("code_tool_git", "Git")
        # The app sizes panes before strips start; wait until they listen.
        for label in ["Yazi", "zsh"]:
            wait_for(lambda: screen(self.sid, self.placed()[label]), lambda content: "python" in content,
                     f"{label} summary never started")
        def fitted(expected):
            heights = lambda: self.heights("Git", "Yazi", "zsh")
            wait_for(heights, lambda h: all(abs(a - b) < 1e-4 for a, b in zip(h, expected)),
                     f"strips never fitted {expected}")
        def screen_with(rows, cell):
            # As the app sizes Git's pane, at the screen's cell height.
            api("com.superlogical.terminal.resize", session_id=self.sid, block_id=self.ids["Git"],
                args={"columns": 80, "rows": rows, "cell_width_px": 8, "cell_height_px": cell})
        # A laptop: 38 rows of 20 px fill .97 of the window, so a row needs a
        # bigger share of it. The strips grow, and Git gives them the space.
        screen_with(38, 20)
        fitted([.9184, .0408, .0408])
        # A 4K monitor gives the space back.
        screen_with(73, 19)
        fitted([.959, .0205, .0205])
        # Later edits keep the fitted height.
        self.action("code_tool_yazi", "Git")
        self.assertEqual(self.heights("Git", "Yazi", "zsh"), [.0205, .959, .0205])
        self.assert_alive()

    def test_focus_does_not_erase_manual_heights(self):
        self.action("workspace_resize", "zsh", grow=True)
        before = self.fingerprint()
        self.action("workspace_focus", "Yazi", direction="down")
        self.assertEqual(self.fingerprint(), before,
                         "entering an already open tool must preserve the split")

    def test_appearance_disables_split_autobalancing(self):
        # CLI sessions have no UI. Capture the actions sent to the client;
        # its auto-balancer must not resize our live/summary replacements.
        source = '''local queued = {}
rex.client.queue = function(name, args) queued[name] = args end
assert(loadfile(rex.args.config))()
local _, err = rex.invoke("workspace_appearance")
if err then error(err, 0) end
return queued
'''
        queued = self.lua(source)
        self.assertEqual(queued.get("client.setting.autobalance_splits"), {"value": False},
                         "client auto-balancing undoes the accordion during summary swaps")

    def test_rapid_focus_keeps_the_accordion_and_processes(self):
        self.action("code_tool_git", "Git")
        # A single connection avoids process startup delays between key steps.
        source = LOAD_ACTIONS + '''for _ = 1, 8 do
  for _, direction in ipairs({ "down", "down", "up", "up" }) do
    local window = assert(rex.session.view{}).windows[1]
    actions.workspace_focus({ session_id = rex.session_id,
      block_id = window.focused_block_id }, { direction = direction })
  end
end
return true
'''
        self.lua(source)
        placed = self.placed()
        r = self.rects()
        self.assertEqual(placed["Git"], self.ids["Git"])
        for label, height in [("Git", .97), ("Yazi", .015), ("zsh", .015)]:
            self.assertAlmostEqual(r[placed[label]][3], height)
        self.assertNotEqual(placed["Yazi"], self.ids["Yazi"])
        self.assertNotEqual(placed["zsh"], self.ids["zsh"])
        self.assert_alive()

    def test_queued_focus_resolves_replaced_live_and_summary_blocks(self):
        self.action("code_tool_git", "Git")
        stale = {"Git": self.placed()["Git"], "Yazi": self.placed()["Yazi"]}
        self.action("code_tool_yazi", "Git")
        # Both IDs have now been detached by an earlier key's expansion.
        for label, target in [("Git", "Yazi"), ("Yazi", "zsh")]:
            with self.subTest(source=label):
                rex("do", "-s", self.sid, "-b", stale[label], str(CONFIG),
                    "--action", "workspace_focus", "--args",
                    json.dumps({"direction": "down"}), "--json", env=self.env)
                self.assertEqual(self.placed()[target], self.ids[target])
                self.assertEqual(self.window()["focused_block_id"], self.ids[target])
        self.assert_alive()

    def test_entering_the_tools_keeps_the_selected_tool(self):
        # From Codex, Rex's nearest pane to the right is the bottom strip.
        self.action("code_tool_yazi", "Git")
        for label, direction in [("Yazi", "left"), ("Claude", "down"), ("Codex", "right")]:
            self.action("workspace_focus", label, direction=direction)
        # The zsh strip Rex focused on the way must not expand afterwards.
        time.sleep(.5)
        self.assertEqual(self.window()["focused_block_id"], self.ids["Yazi"])
        r = self.rects()
        self.assertAlmostEqual(r[self.ids["Yazi"]][3], .97)
        self.assert_alive()

    def test_entering_the_tools_returns_to_the_last_open_split(self):
        self.action("code_tool_yazi", "Git")
        self.action("workspace_resize", "zsh", grow=True)
        before = self.fingerprint()
        self.action("workspace_focus", "Yazi", direction="left")
        self.action("workspace_focus", "Codex", direction="right")
        self.assertEqual(self.window()["focused_block_id"], self.ids["Yazi"],
                         "the open zsh split is nearer, but Yazi was the tool left")
        self.assertEqual(self.fingerprint(), before)

    def test_growing_collapsed_tool_opens_a_split(self):
        self.action("code_tool_git", "Git")
        self.action("workspace_resize", grow=True)
        r = self.rects()
        self.assertAlmostEqual(r[self.ids["zsh"]][3], .065)
        self.assertAlmostEqual(r[self.ids["Git"]][3], .92)
        self.action("workspace_focus", "Git", direction="down")
        r = self.rects()
        self.assertAlmostEqual(r[self.ids["zsh"]][3], .065,
                               msg="opening Yazi must preserve the zsh split")
        self.assertAlmostEqual(r[self.ids["Yazi"]][3], .92)
        self.assert_alive()

    def test_tool_open_alone_resizes_the_column_width(self):
        # It already fills the column's height: growing it did nothing before.
        self.action("code_tool_yazi", "Git")
        for grow, width in [(True, .50), (True, .55), (False, .50), (False, .45), (False, .40)]:
            self.action("workspace_resize", "Yazi", grow=grow)
            r = self.rects()
            with self.subTest(grow=grow, width=width):
                self.assertAlmostEqual(r[self.ids["Yazi"]][2], width)
                self.assertAlmostEqual(r[self.ids["Yazi"]][3], .97)
                self.assertAlmostEqual(r[self.ids["Claude"]][2], 1 - width)
        self.assert_alive()

    def test_describe_writes_the_model(self):
        self.action("code_tool_git", "Git")
        self.assertEqual(self.describe(), "(row (col Claude Codex) (acc Git* Yazi zsh))")

    def test_barf_and_slurp_undo_each_other(self):
        self.action("code_tool_git", "Git")
        before = self.describe()
        self.action("workspace_barf", "Git")
        self.assertEqual(self.describe(), "(row (col Claude Codex) (col (acc Git* Yazi) zsh))")
        self.assertEqual(self.placed()["zsh"], self.ids["zsh"],
                         "a barfed tool shows its program, not a summary")
        self.assertEqual(self.heights("Git", "Yazi", "zsh"), [.485, .015, .5])
        self.assertEqual(self.window()["focused_block_id"], self.ids["Git"])
        self.action("workspace_slurp", "Git", direction="down")
        self.assertEqual(self.describe(), before)
        self.assertEqual(self.heights("Git", "Yazi", "zsh"), [.97, .015, .015])
        self.assertNotEqual(self.placed()["zsh"], self.ids["zsh"])
        self.assert_alive()

    def test_barf_and_slurp_at_the_top(self):
        self.action("code_tool_yazi", "Git")
        self.action("workspace_barf", "Yazi", edge="top")
        self.assertEqual(self.describe(), "(row (col Claude Codex) (col Git (acc Yazi* zsh)))")
        self.assertEqual(self.heights("Git", "Yazi", "zsh"), [.5, .485, .015])
        self.action("workspace_slurp", "Yazi", direction="up")
        self.assertEqual(self.describe(), "(row (col Claude Codex) (acc Git Yazi* zsh))")
        self.assertEqual(self.heights("Git", "Yazi", "zsh"), [.015, .97, .015])
        self.assert_alive()

    def test_slurp_from_the_side_and_barf_below(self):
        self.action("code_tool_git", "Git")
        # Beside Git, at the top, is Claude rather than Codex.
        self.assertEqual(self.action("workspace_slurp", "Git", direction="left"), {"slurped": "Claude"})
        self.assertEqual(self.describe(), "(row Codex (acc Git* Yazi zsh Claude))")
        self.assertEqual(self.heights("Git", "Claude"), [.955, .015])
        self.assertEqual(self.window()["focused_block_id"], self.ids["Git"])
        self.action("workspace_barf", "Git")
        self.assertEqual(self.describe(), "(row Codex (col (acc Git* Yazi zsh) Claude))")
        # Claude takes half the column; Git, the largest member, gives it.
        self.assertEqual(self.heights("Git", "Claude"), [.47, .5])
        self.assertEqual(self.placed()["Claude"], self.ids["Claude"])
        # Nothing to the right of the tools: slurping there changes nothing.
        before = self.fingerprint()
        self.assertIsNone(self.action("workspace_slurp", "Git", direction="right"))
        self.assertEqual(self.fingerprint(), before)
        self.assert_alive()

    def test_wrap_slurp_and_splice(self):
        self.action("code_tool_git", "Git")
        self.assertEqual(self.action("workspace_wrap", "Claude"), {"wrapped": "Claude"})
        self.assertEqual(self.describe(),
                         "(row (col (acc Claude*) Codex) (acc Git* Yazi zsh))")
        self.action("workspace_slurp", "Claude", direction="down")
        self.assertEqual(self.describe(), "(row (acc Claude* Codex) (acc Git* Yazi zsh))")
        self.assertEqual(self.heights("Claude", "Codex"), [.985, .015])
        self.assertNotEqual(self.placed()["Codex"], self.ids["Codex"], "Codex collapses to a summary")
        self.action("workspace_splice", "Claude")
        self.assertEqual(self.describe(), "(row (col Claude Codex) (acc Git* Yazi zsh))")
        self.assertEqual(self.heights("Claude", "Codex"), [.5, .5])
        self.assertEqual(self.placed()["Codex"], self.ids["Codex"])
        self.assertEqual(self.window()["focused_block_id"], self.ids["Claude"])
        self.assert_alive()

    def test_split_and_join_undo_each_other(self):
        self.action("code_tool_yazi", "Git")
        self.action("workspace_split", "Yazi")
        self.assertEqual(self.describe(),
                         "(row (col Claude Codex) (col (acc Git*) (acc Yazi* zsh)))")
        self.assertEqual(self.heights("Git", "Yazi", "zsh"), [.4925, .4925, .015])
        # Focus crosses between them without collapsing either.
        self.action("workspace_focus", "Yazi", direction="up")
        self.assertEqual(self.window()["focused_block_id"], self.ids["Git"])
        self.action("workspace_focus", "Git", direction="down")
        self.assertEqual(self.window()["focused_block_id"], self.ids["Yazi"])
        self.assertEqual(self.heights("Git", "Yazi", "zsh"), [.4925, .4925, .015])
        self.action("workspace_join", "Yazi")
        self.assertEqual(self.describe(), "(row (col Claude Codex) (acc Git Yazi* zsh))")
        self.assertEqual(self.heights("Git", "Yazi", "zsh"), [.015, .97, .015])
        self.assert_alive()

    def test_eject_the_focused_member(self):
        self.action("code_tool_git", "Git")
        self.action("workspace_eject", "Git")
        self.assertEqual(self.describe(), "(row (col Claude Codex) (col (acc Yazi* zsh) Git))")
        self.assertEqual(self.heights("Yazi", "zsh", "Git"), [.485, .015, .5])
        self.assertEqual(self.window()["focused_block_id"], self.ids["Git"])
        self.assert_alive()

    def test_new_pane_in_the_tools_joins_the_accordion(self):
        self.action("code_tool_git", "Git")
        added = self.action("workspace_new_pane", "Git")
        self.assertEqual(added["tool"], "zsh 2")
        self.assertEqual(self.column(),
                         [("Git", .015, False), ("zsh 2", .955, True),
                          ("Yazi", .015, False), ("zsh", .015, False)],
                         "the new terminal opens expanded below Git, which collapses")
        self.assertEqual(self.placed()["zsh 2"], added["block_id"])
        self.assertNotEqual(self.placed()["Git"], self.ids["Git"], "collapsed Git shows a summary")
        self.assertEqual(self.process(added["block_id"])["child"]["cwd"], str(self.repo))
        # It is one of the tools now: moving focus collapses and expands it.
        self.action("workspace_focus", "zsh 2", direction="up")
        self.assertEqual(self.placed()["Git"], self.ids["Git"])
        strip = self.placed()["zsh 2"]
        self.assertNotEqual(strip, added["block_id"])
        wait_for(lambda: screen(self.sid, strip), lambda c: "zsh 2" in c,
                 "the new tool's strip never showed its summary")
        self.action("workspace_focus", "Git", direction="down")
        self.assertEqual(self.placed()["zsh 2"], added["block_id"])
        # Another joins below it, and the column keeps every strip.
        self.action("workspace_new_pane", "zsh 2")
        self.assertEqual([(label, height) for label, height, _ in self.column()],
                         [("Git", .015), ("zsh 2", .015), ("zsh 3", .94),
                          ("Yazi", .015), ("zsh", .015)])
        self.assert_alive()

    def test_closing_an_added_tool_returns_its_space(self):
        self.action("code_tool_git", "Git")
        added = self.action("workspace_new_pane", "Git")
        self.action("workspace_close", "zsh 2")
        self.assertNotIn(added["block_id"],
                         {b["block_id"] for b in api("session.list_blocks", session_id=self.sid)["blocks"]})
        self.assertEqual(self.column(),
                         [("Git", .97, True), ("Yazi", .015, False), ("zsh", .015, False)])
        self.assertEqual(self.placed()["Git"], self.ids["Git"],
                         "Git's program, not its stretched summary, takes the space back")
        self.assert_alive()

    def test_closing_an_open_member_opens_one_other(self):
        # Rex gives a closed block's space to its sibling in the split tree,
        # here the Yazi and zsh pair, which would both open halfway.
        self.action("code_tool_git", "Git")
        self.action("workspace_close", "Git")
        self.assertEqual(self.describe(), "(row (col Claude Codex) (acc Yazi* zsh))")
        self.assertEqual(self.heights("Yazi", "zsh"), [.985, .015])
        self.assertEqual(self.window()["focused_block_id"], self.ids["Yazi"])
        self.assertEqual(self.placed()["Yazi"], self.ids["Yazi"])

    def test_closing_a_member_keeps_the_rest_of_its_column(self):
        self.action("code_tool_git", "Git")
        self.action("workspace_barf", "Git")
        self.action("workspace_close", "Git")
        self.assertEqual(self.describe(), "(row (col Claude Codex) (col (acc Yazi*) zsh))")
        self.assertEqual(self.heights("Yazi", "zsh"), [.5, .5])

    def test_a_wrapped_pane_resizes_as_it_did(self):
        self.action("workspace_resize", "Claude", grow=True)
        plain = self.heights("Claude", "Codex")
        self.action("workspace_resize", "Claude", grow=False)
        self.action("workspace_wrap", "Claude")
        self.action("workspace_resize", "Claude", grow=True)
        self.assertEqual(self.heights("Claude", "Codex"), plain)
        self.assertAlmostEqual(self.rects()[self.ids["Claude"]][2], .55)

    def test_an_accordion_sharing_a_column_resizes_against_its_neighbour(self):
        self.action("code_tool_git", "Git")
        self.action("workspace_barf", "Git")
        self.action("workspace_resize", "Git", grow=True)
        self.assertEqual(self.heights("Git", "Yazi", "zsh"), [.535, .015, .45])
        self.assertAlmostEqual(self.rects()[self.ids["Git"]][2], .45, msg="the column keeps its width")
        self.assert_round_trip("workspace_resize", "Git", {"grow": False}, {"grow": True})
        self.assert_alive()

    def test_split_accordions_resize_against_each_other(self):
        # Beside another accordion, its largest member gives or takes the space.
        self.action("code_tool_yazi", "Git")
        self.action("workspace_split", "Yazi")
        self.action("workspace_resize", "Git", grow=True)
        self.assertEqual(self.heights("Git", "Yazi", "zsh"), [.5425, .4425, .015])
        self.action("workspace_resize", "Yazi", grow=True)
        self.assertEqual(self.heights("Git", "Yazi", "zsh"), [.4925, .4925, .015])
        self.assertAlmostEqual(self.rects()[self.ids["Git"]][2], .45, msg="the column keeps its width")
        self.assert_alive()

    def test_new_pane_elsewhere_splits_as_usual(self):
        self.action("code_tool_git", "Git")
        before = self.fingerprint()
        source = '''local queued = {}
rex.client.queue = function(name) queued[#queued + 1] = name end
''' + LOAD_ACTIONS + '''actions.workspace_new_pane({ session_id = rex.session_id, block_id = rex.args.block }, {})
return queued
'''
        self.assertEqual(self.lua(source, block=self.ids["Claude"]), ["pane.split.auto"])
        self.assertEqual(self.fingerprint(), before)

    def test_shrink_grow_round_trip_and_agent_limits(self):
        self.action("code_tool_git", "Git")
        for label in ["Git", "Claude"]:
            with self.subTest(label=label):
                self.assert_round_trip("workspace_resize", label, {"grow": False}, {"grow": True})
        self.assert_alive()

    def test_summary_is_one_line_with_live_git_status(self):
        subprocess.run(["git", "init", "--initial-branch=summary-test", str(self.repo)],
                       check=True, capture_output=True)
        (self.repo / "changed.txt").write_text("untracked\n")
        self.action("code_tool_git", "Git")
        bid = self.placed()["Yazi"]
        content = wait_for(lambda: screen(self.sid, bid, trim=True),
                           lambda c: "summary-test" in c and "?1" in c,
                           "missing Git summary")
        self.assertEqual(len([line for line in content.splitlines() if line.strip()]), 1)
        (self.repo / "another.txt").write_text("also untracked\n")
        # Git is re-read every five seconds while the summary shows.
        wait_for(lambda: screen(self.sid, bid, trim=True), lambda c: "?2" in c,
                 "Git summary did not refresh", tries=80)

    def test_hidden_summary_does_no_periodic_work(self):
        self.action("code_tool_git", "Git")
        summary = self.placed()["Yazi"]
        pid = wait_for(lambda: self.summary_pid(summary), bool, "summary never started")
        self.action("code_tool_yazi", "Git")
        self.assertEqual(self.placed()["Yazi"], self.ids["Yazi"])
        time.sleep(1.5)
        before = reaped_child_cpu(pid)
        time.sleep(4)
        self.assertEqual(reaped_child_cpu(pid), before, "a hidden summary must not poll Rex or Git")

    def test_help_is_generated_from_the_bindings(self):
        result = self.action("workspace_help", "Claude")
        content = wait_for(lambda: screen(self.sid, result["block_ids"][0], trim=True),
                           lambda c: "Press any key to close." in c, "help never rendered")
        for line in ["Ctrl+Shift+H/J/K/L       Focus left / down / up / right",
                     "Ctrl+Alt+Shift+Up/Down   Move horizontal divider",
                     "Ctrl+Shift+S             Enter / leave scroll mode",
                     "j, Down, k, Up           Scroll down / up one line"]:
            self.assertIn(line, content)

    def test_divider_keys_round_trip_at_limits(self):
        self.action("code_tool_git", "Git")
        self.assert_round_trip("workspace_resize_height", "Git",
                               {"direction": "up"}, {"direction": "down"})

    def test_native_close_of_summary_closes_hidden_program(self):
        self.action("code_tool_git", "Git")
        api("block.close", session_id=self.sid, block_id=self.placed()["zsh"])
        wait_for(lambda: api("session.list_blocks", session_id=self.sid)["blocks"],
                 lambda blocks: self.ids["zsh"] not in {b["block_id"] for b in blocks},
                 "closing a summary left its program detached and running")
        self.action("workspace_focus", "Git", direction="down")
        self.assertEqual(self.placed()["Yazi"], self.ids["Yazi"])

    def test_layout_cycle_restores_full_content(self):
        self.action("code_tool_git", "Git")
        self.action("workspace_next_layout", "Git")
        self.assertEqual(set(self.placed().values()), set(self.ids.values()),
                         "a full-size pane must show its program, not its summary")
        self.assert_alive()

    def test_closing_window_does_not_leave_hidden_tools_running(self):
        self.action("code_tool_git", "Git")
        api("session.close_window", session_id=self.sid, window_id=self.window()["window_id"])
        wait_for(lambda: api("session.list_blocks", session_id=self.sid)["blocks"],
                 lambda blocks: not blocks, "window close left detached tools")

    def test_focus_and_expand_make_few_requests(self):
        # Every layout or focus change wakes each summary strip, and each read
        # or state write delays the key. Count them so they cannot creep back.
        self.action("code_tool_git", "Git")
        steps = [{"action": "workspace_focus", "block_id": self.ids["Git"], "args": {"direction": "down"}},
                 {"action": "code_tool_yazi", "block_id": self.ids["Yazi"], "args": {}}]
        counts = self.count_requests(steps)
        self.assertEqual(self.placed()["Yazi"], self.ids["Yazi"])
        # The session's state file already exists, so no save lists sessions.
        limits = [
            # Two dividers move, Yazi and Git swap with their summaries, and focus
            # goes straight to Yazi rather than via the strip. Both syncs share
            # one block list.
            {"view": 3, "list_blocks": 1, "focus_block": 1, "focus_direction": 0, "resize_pane": 2,
             "move_block": 2, "detach_block": 2, "swap_blocks": 0, "load": 1, "save": 1,
             "session.list": 0},
            # Expanding the focused, expanded tool changes nothing.
            {"view": 1, "list_blocks": 1, "focus_block": 0, "focus_direction": 0, "resize_pane": 0,
             "move_block": 0, "detach_block": 0, "swap_blocks": 0, "load": 1, "save": 0,
             "session.list": 0},
        ]
        self.assert_within(steps, counts, limits)

    def test_accordion_edits_make_few_requests(self):
        self.action("code_tool_git", "Git")
        git = self.ids["Git"]
        steps = [{"action": "workspace_barf", "block_id": git, "args": {}},
                 {"action": "workspace_slurp", "block_id": git, "args": {"direction": "down"}},
                 {"action": "workspace_eject", "block_id": git, "args": {}}]
        counts = self.count_requests(steps)
        self.assertEqual(self.describe(), "(row (col Claude Codex) (col (acc Yazi* zsh) Git))")
        self.assertEqual(self.heights("Yazi", "zsh", "Git"), [.485, .015, .5])
        limits = [
            # Two dividers move, and zsh's program replaces its summary.
            {"view": 3, "resize_pane": 2, "move_block": 1, "detach_block": 1},
            # zsh already shares the column: nothing moves but two dividers,
            # and the window is read again only after they move.
            {"view": 3, "resize_pane": 2, "move_block": 1, "detach_block": 1},
            # Open Git moves to the bottom and the dividers move once, to the
            # heights barf gives; Yazi's program replaces its summary.
            {"view": 4, "resize_pane": 2, "move_block": 2, "detach_block": 1},
        ]
        self.assert_within(steps, counts, limits)
        self.assert_alive()

    def test_saving_forgets_closed_windows_but_not_other_sessions(self):
        # Each session saves to its own file. Its first save also deletes the
        # files of sessions that have ended; every save forgets its closed windows.
        other = api("session.create", label="rex-layout-regression-other",
                    initial_windows=[{"window_label": "other", "layout": pane("Terminal")}])
        self.addCleanup(api, "session.destroy", session_id=other["session_id"])
        elsewhere = api("session.view", session_id=other["session_id"])["windows"][0]["window_id"]
        ended = "session:00000000-0000-7000-8000-000000000000"
        entry = {"members": {}, "history": [], "project": "/elsewhere"}
        state = Path(self.env["REX_WORKSPACE_STATE"])
        (state / f"{self.sid}.json").unlink()
        for session, window in [(other["session_id"], elsewhere),
                                (ended, "window:00000000-0000-7000-8000-000000000002")]:
            (state / f"{session}.json").write_text(json.dumps({"windows": {window: entry}}))
        self.action("workspace_resize", "Claude", grow=True)
        self.assertEqual({path.name for path in state.iterdir()},
                         {f"{self.sid}.json", f"{other['session_id']}.json"})
        mine = state / f"{self.sid}.json"
        saved = json.loads(mine.read_text())
        saved["windows"]["window:00000000-0000-7000-8000-000000000001"] = entry  # closed here
        mine.write_text(json.dumps(saved))
        self.action("workspace_resize", "Git", grow=False)
        self.assertEqual(set(json.loads(mine.read_text())["windows"]), {self.window()["window_id"]})

    def test_maintenance_opens_interactive_host_tabs_and_preserves_workspace(self):
        # Substitute only the maintenance scripts: never update the real host.
        dotfiles = Path(self.tmp.name) / "src/github.com/tteggel/.dotfiles"
        (dotfiles / "scripts").mkdir(parents=True)
        self.env["HOME"] = self.tmp.name
        before = self.fingerprint()
        for kind, title, status in [("update", "Update system", 0),
                                    ("rebuild", "Rebuild system", 7)]:
            with self.subTest(kind=kind):
                script = dotfiles / f"scripts/{kind}-system.sh"
                script.write_text(f"test -t 0 || exit 99\nprintf 'HOST {kind} READY\\n'\n"
                                  f"pwd\nexit {status}\n")
                self.action(f"system_{kind}", "Claude")
                windows = api("session.view", session_id=self.sid)["windows"]
                maintenance = next(w for w in windows if w["label"] == title)
                bid = maintenance["layers"][0]["blocks"][0]["block_id"]
                wait_for(lambda: screen(self.sid, bid),
                         lambda c: (f"HOST {kind} READY" in c and str(dotfiles) in c
                                    and f"Command finished (exit {status})" in c),
                         "maintenance output unavailable")
                self.assertEqual(self.fingerprint(), before)
                self.assert_alive()

    # Summary strips keep one Rex connection each and share Git reads: keys
    # and background tabs must not make them start processes. The probes'
    # strips name them python, and show the repository's directory.
    def summaries_shown(self, *expected):
        placed = self.placed()
        for label in ["Yazi", "zsh"]:
            wait_for(lambda: screen(self.sid, placed[label], trim=True),
                     lambda c: "python" in c and "repo" in c and all(text in c for text in expected),
                     f"{label} summary never showed {expected}")
        return placed

    def summary_pid(self, bid):
        """The summary program's pid. Its strip runs it in a restart loop."""
        loop = self.process(bid)["child"]["pid"]
        for child in Path(f"/proc/{loop}/task/{loop}/children").read_text().split():
            try:
                if b"summary.py" in Path(f"/proc/{child}/cmdline").read_bytes():
                    return int(child)
            except FileNotFoundError:
                pass
        return None

    def git_status_runs(self):
        """Make the tools' directory a repository that counts `git status` runs."""
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        (self.repo / "changed.txt").write_text("untracked\n")
        log, hook = Path(self.tmp.name) / "fsmonitor.log", Path(self.tmp.name) / "fsmonitor"
        hook.write_text(f'#!/bin/sh\necho >> "{log}"\nexit 1\n')
        hook.chmod(0o755)
        subprocess.run(["git", "-C", str(self.repo), "config", "core.fsmonitor", str(hook)], check=True)
        # Git may consult the hook more than once for each status.
        subprocess.run(["git", "--no-optional-locks", "-C", str(self.repo), "status",
                        "--porcelain=v2", "--branch", "--show-stash"], check=True, capture_output=True)
        per_status = len(log.read_text().splitlines())
        if not per_status:
            self.skipTest("git status does not consult core.fsmonitor")
        return lambda: len(log.read_text().splitlines()) / per_status

    def test_summaries_survive_another_session_ending(self):
        self.action("code_tool_git", "Git")
        placed = self.summaries_shown()
        pids = {label: self.summary_pid(placed[label]) for label in ["Yazi", "zsh"]}
        other = api("session.create", label="rex-summary-bystander",
                    initial_windows=[{"window_label": "bystander", "layout": pane("Bystander")}])
        api("session.destroy", session_id=other["session_id"])
        time.sleep(1)
        self.assertEqual(self.placed(), placed)
        for label, pid in pids.items():
            self.assertEqual(self.summary_pid(placed[label]), pid,
                             f"{label} summary ended with another session")
        self.assert_alive()

    def test_clicking_a_strip_expands_its_tool(self):
        self.action("code_tool_git", "Git")
        strip = self.summaries_shown()["Yazi"]
        # A click focuses the strip, as this does.
        api("session.focus_block", session_id=self.sid, block_id=strip)
        window = wait_for(self.window, lambda w: w["focused_block_id"] == self.ids["Yazi"],
                          "focusing a strip did not expand its tool")
        r = rects(window["layers"][0]["layout"])
        self.assertAlmostEqual(r[self.ids["Yazi"]][3], .97)
        self.assertAlmostEqual(r[self.placed()["Git"]][3], .015)
        self.assert_alive()

    def test_crashed_summary_restarts_and_keeps_its_tool(self):
        self.action("code_tool_git", "Git")
        placed = self.summaries_shown()
        crashed = self.summary_pid(placed["zsh"])
        os.kill(crashed, signal.SIGKILL)
        wait_for(lambda: self.summary_pid(placed["zsh"]), lambda pid: pid not in (None, crashed),
                 "a crashed summary did not start again", tries=50)
        # An action reconciles summaries with their tools.
        self.action("workspace_focus", "Git", direction="down")
        self.assertEqual(self.placed()["zsh"], placed["zsh"],
                         "a crashed summary's strip must stay in the layout")
        self.assert_alive()

    def test_focus_keys_start_no_processes_from_summaries(self):
        self.action("code_tool_git", "Git")
        placed = self.summaries_shown()
        time.sleep(.5)
        pids = {label: self.summary_pid(placed[label]) for label in ["Yazi", "zsh"]}
        before = {label: reaped_child_cpu(pid) for label, pid in pids.items()}
        for _ in range(5):
            self.action("workspace_focus", "Claude", direction="down")
            self.action("workspace_focus", "Codex", direction="up")
        time.sleep(.5)
        self.assertEqual({label: reaped_child_cpu(pid) for label, pid in pids.items()}, before,
                         "summaries must hear focus changes over their one connection")

    def test_strips_showing_one_repository_share_git_reads(self):
        runs = self.git_status_runs()
        self.action("code_tool_git", "Git")
        self.summaries_shown("?1")
        start = runs()
        time.sleep(10.5)
        # Refreshing separately, two strips would read four or five times.
        self.assertLessEqual(runs() - start, 3)

    def test_summary_in_background_tab_reads_git_only_once_shown(self):
        runs = self.git_status_runs()
        self.action("code_tool_git", "Git")
        strip = self.summaries_shown("?1")["Yazi"]
        tab = self.window()["window_id"]
        api("session.new_window", session_id=self.sid, layout=pane("Elsewhere"))
        time.sleep(.5)
        start = runs()
        time.sleep(6)
        self.assertEqual(runs(), start, "a summary in a background tab must not poll Git")
        (self.repo / "another.txt").write_text("also untracked\n")
        api("session.focus_window", session_id=self.sid, window_id=tab)
        wait_for(lambda: screen(self.sid, strip, trim=True), lambda c: "?2" in c,
                 "returning to the tab did not refresh Git", tries=15)

    # What tools report reaches their strips: a shell's own tool, added beside
    # the probes, runs each case. Writing to it while it is collapsed is typing
    # into a hidden terminal.
    def collapsed_shell(self):
        """A zsh tool, collapsed to its strip: its live block and its strip."""
        self.action("code_tool_git", "Git")
        added = self.action("workspace_new_pane", "Git")
        self.action("workspace_focus", "zsh 2", direction="up")
        strip = self.placed()["zsh 2"]
        wait_for(lambda: screen(self.sid, strip, trim=True), lambda c: "zsh 2" in c,
                 "the shell's strip never showed")
        return added["block_id"], strip

    def type_into(self, bid, text):
        api("com.superlogical.terminal.write", session_id=self.sid, block_id=bid, args={"data": text})

    def test_strip_alerts_wait_until_the_tool_is_seen(self):
        live, strip = self.collapsed_shell()
        # A shell reports the command it starts, as config/rex/command-status.zsh does.
        title = base64.b64encode(b"fake job").decode()
        self.type_into(live, r"printf '\033]9;Build finished\a\033]7501;state=working:app=job:id=command:"
                             f"title={title}" r"\033\\'; sleep 60" "\r")
        wait_for(lambda: screen(self.sid, strip, trim=True),
                 lambda c: "fake job" in c and "Build finished" in c,
                 "the strip never named the command or showed its notification")
        # Expanding the tool shows it, which clears its alerts.
        self.action("workspace_focus", "Git", direction="down")
        self.assertEqual(self.placed()["zsh 2"], live)
        time.sleep(.5)
        self.action("workspace_focus", "zsh 2", direction="up")
        wait_for(lambda: screen(self.sid, strip, trim=True),
                 lambda c: "fake job" in c and "Build finished" not in c,
                 "seeing the tool did not clear its alert")

    def test_strip_shows_a_programs_own_status(self):
        live, strip = self.collapsed_shell()
        agent = Path(self.tmp.name) / "agent.py"
        agent.write_text("import sys, time\n"
                         r"sys.stdout.write('\x1b]7501;state=blocked:kind=permission:app=agent\x1b\\')" "\n"
                         "sys.stdout.flush()\ntime.sleep(60)\n")
        self.type_into(live, f"python3 {agent}\r")
        wait_for(lambda: screen(self.sid, strip, trim=True), lambda c: "needs permission" in c,
                 "the strip never showed the program's status")

    def test_file_manager_strip_counts_its_directory(self):
        (self.repo / "folder").mkdir()
        (self.repo / "file.txt").write_text("x\n")
        live, strip = self.collapsed_shell()
        self.type_into(live, "yazi\r")
        wait_for(lambda: screen(self.sid, strip, trim=True),
                 lambda c: "yazi" in c and "1 dir, 1 file," in c,
                 "the file manager's strip never counted its directory")

    def test_summary_in_background_tab_ignores_keys(self):
        self.action("code_tool_git", "Git")
        pid = self.summary_pid(self.summaries_shown()["Yazi"])
        tabs = api("session.new_window", session_id=self.sid,
                   layout=split("vertical", .5, pane("One"), pane("Two")))["block_ids"]
        time.sleep(1.5)
        # In the background the summary's one child is its connection to Rex.
        # Events arrive without it writing anything, and each request is a
        # write. Rex's Go runtime also wakes itself with 8-byte writes.
        watcher = Path(f"/proc/{pid}/task/{pid}/children").read_text().split()[0]
        def written():
            io = dict(line.split(": ") for line in Path(f"/proc/{watcher}/io").read_text().splitlines())
            return int(io["wchar"]), int(io["syscw"])
        before = written()
        for block in tabs * 5:
            api("session.focus_block", session_id=self.sid, block_id=block)
            time.sleep(.2)
        time.sleep(1.5)
        size, count = (now - then for now, then in zip(written(), before))
        self.assertEqual(size, 8 * count, "a summary in a background tab must not read every view")

    def test_summary_behind_zoomed_pane_returns_on_unzoom(self):
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        (self.repo / "changed.txt").write_text("untracked\n")
        self.action("code_tool_git", "Git")
        strip = self.summaries_shown("?1")["Yazi"]
        api("session.zoom_block", session_id=self.sid, block_id=self.ids["Claude"], zoom=True)
        (self.repo / "another.txt").write_text("also untracked\n")
        # Past GIT_FRESH, so the strip cannot reuse a read from before the zoom.
        time.sleep(1.5)
        api("session.zoom_block", session_id=self.sid, block_id=self.ids["Claude"], zoom=False)
        wait_for(lambda: screen(self.sid, strip, trim=True), lambda c: "?2" in c,
                 "unzooming did not refresh Git", tries=15)


class Bindings(unittest.TestCase):
    def test_no_ctrl_alt_key_is_an_altgr_character(self):
        # Ctrl+Alt is AltGr on Windows. With the UK layout these keys type
        # a character (Ctrl+Alt+Shift+E typed É), and Rex never sees the key.
        keys = re.findall(r'"((?:\w+/)?ctrl\+alt\+(?:shift\+)?[^"+]+)"', CONFIG.read_text())
        self.assertTrue(keys)
        for key in keys:
            self.assertNotIn(key.rsplit("+", 1)[1], set("aeiou4`"), key)


class Projects(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="rex-project-test-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.repo = self.root / "project with spaces"
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        subprocess.run(["git", "-C", str(self.repo), "remote", "add", "origin",
                        "git@github.com:example-team/example-repo.git"], check=True)
        self.picker = self.root / "session-picker"
        self.picker.write_text('#!/bin/bash\nif [ "$1" = --record ]; then\n'
                               f'exec bash {CONFIG.parents[2] / "scripts/session-picker.sh"} "$@"\n'
                               f'fi\nprintf "%s\\n" "$@" > {self.root / "picker-args"}\n'
                               'printf "PICKER READY\\n"\nread -r\n')
        self.picker.chmod(0o755)
        self.env = os.environ | {
            "HOME": str(self.root), "XDG_STATE_HOME": str(self.root / "state"),
            "XDG_DATA_HOME": str(self.root / "data"), "XDG_CACHE_HOME": str(self.root / "cache"),
            "REX_WORKSPACE_STATE": str(self.root / "workspace"),
            "REX_WORKSPACE_SUMMARY": str(CONFIG.with_name("summary.py")),
            "REX_WORKSPACE_CONFIG": str(CONFIG),
            "REX_SESSION_PICKER": str(self.picker),
        }
        self.config = self.root / "init.lua"
        # Keep real Rex layouts and process handling. Substitute only commands
        # that would start interactive agents against the test repository.
        self.config.write_text('''rex.ui.input = function() error("Project picker still asks for a path", 0) end
local create = rex.session.new_window
rex.session.new_window = function(args)
  local function probe(node)
    if node.block then
      if node.block.flavor == "com.superlogical.terminal.shell" then
        node.block.options.shell = "none"
        node.block.options.command = { "python3", "-u", "-c", %s }
      end
    else probe(node.split.before); probe(node.split.after) end
  end
  probe(args.layout)
  return create(args)
end
assert(loadfile(%s))()
''' % (json.dumps(PROBE), json.dumps(str(CONFIG))))
        result = api("session.create", label="rex-project-regression", initial_windows=[{
            "window_label": "original", "layout": pane("Terminal", str(self.repo))}])
        self.sid = result["session_id"]
        self.addCleanup(lambda: api("session.destroy", session_id=self.sid))
        self.bid = api("session.view", session_id=self.sid)["windows"][0]["focused_block_id"]

    def action(self, name, block_id=None, **args):
        return rex("do", "-s", self.sid, "-b", block_id or self.bid, str(self.config), "--action", name,
                   "--args", json.dumps(args), "--json", env=self.env)

    def test_coding_tab_uses_origin_owner_and_repo_and_records_recent(self):
        result = self.action("code_layout", cwd=str(self.repo))
        window = next(w for w in api("session.view", session_id=self.sid)["windows"]
                      if w["window_id"] == result["window_id"])
        self.assertEqual(window["label"], "example-team/example-repo")
        self.assertEqual((self.root / "state/session-picker/recent").read_text().splitlines(),
                         [str(self.repo)])

    def test_native_file_browser_starts_in_project_and_keeps_its_directory(self):
        subdir = self.repo / "folder with spaces"
        subdir.mkdir()
        (subdir / "one.txt").write_text("1")
        (subdir / "two.txt").write_text("2")
        result = self.action("code_layout", cwd=str(self.repo))
        git, files = result["block_ids"][2:4]

        def window():
            return next(w for w in api("session.view", session_id=self.sid)["windows"]
                        if w["window_id"] == result["window_id"])

        def file_block():
            return next(b["block_id"] for layer in window()["layers"] for b in layer["blocks"]
                        if b["label"] == "Files")

        blocks = api("session.list_blocks", session_id=self.sid)["blocks"]
        native = next(b for b in blocks if b["block_id"] == files)
        self.assertEqual(native["flavor"], "com.superlogical.fs.browser")
        self.assertEqual(native["placement"], "detached")
        strip = file_block()
        wait_for(lambda: screen(self.sid, strip, trim=True),
                 lambda c: "Files" in c and "1 dir, 0 files," in c,
                 "collapsed native browser did not count the project directory")
        self.action("code_tool_yazi", git)
        self.assertEqual(file_block(), files)
        api("com.superlogical.fs.resize", session_id=self.sid, block_id=files,
            args={"columns": 80, "rows": 24})
        def browser_screen(bid=files):
            return api("com.superlogical.fs.format", session_id=self.sid, block_id=bid,
                       args={"trim": True})["content"]
        wait_for(browser_screen, lambda c: "folder with spaces/" in c,
                 "native browser did not open in the project directory")
        subprocess.run(["rex", "send-key", "-s", self.sid, "-b", files, "enter"], check=True)
        wait_for(browser_screen, lambda c: "one.txt" in c, "could not navigate into the folder")
        self.action("code_tool_git", files)
        self.assertEqual(file_block(), strip)
        wait_for(lambda: screen(self.sid, strip, trim=True),
                 lambda c: "0 dirs, 2 files," in c,
                 "collapsed browser did not follow the directory change")
        self.action("code_tool_yazi", git)
        self.assertEqual(file_block(), files)
        self.assertIn("one.txt", browser_screen())
        opened = self.action("run_yazi", files)["block_ids"][0]
        api("com.superlogical.fs.resize", session_id=self.sid, block_id=opened,
            args={"columns": 80, "rows": 24})
        wait_for(lambda: browser_screen(opened), lambda c: "one.txt" in c,
                 "Files palette action did not inherit the browser's current directory")

    def test_project_opens_with_the_server_service_path(self):
        # A login shell adds wrapper dependencies to PATH. The real picker
        # calls Rex from its service environment, where those may be absent.
        pid = rex("server", "status", "--json")["pid"]
        environment = Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")
        self.env["PATH"] = next(item[5:].decode() for item in environment if item.startswith(b"PATH="))
        opened = subprocess.run(["rex", "do", "-s", self.sid, "-b", self.bid, str(self.config),
                                 "--action", "code_project_open", "--args",
                                 json.dumps({"cwd": str(self.repo)}), "--json"],
                                env=self.env, capture_output=True, text=True)
        self.assertEqual(opened.returncode, 0, opened.stderr)
        result = json.loads(opened.stdout)
        window = next(w for w in api("session.view", session_id=self.sid)["windows"]
                      if w["window_id"] == result["window_id"])
        self.assertEqual(window["label"], "example-team/example-repo")

    def test_directory_without_remote_uses_basename(self):
        directory = self.root / "scratch project"
        directory.mkdir()
        result = self.action("code_layout", cwd=str(directory))
        window = next(w for w in api("session.view", session_id=self.sid)["windows"]
                      if w["window_id"] == result["window_id"])
        self.assertEqual(window["label"], "scratch project")

    def test_picker_reuses_live_project_and_reopens_after_tab_is_closed(self):
        first = self.action("code_layout", cwd=str(self.repo))
        self.action("code_project_open", cwd=str(self.repo))
        view = api("session.view", session_id=self.sid)
        self.assertEqual(len(view["windows"]), 2)
        self.assertEqual(view["active_window_id"], first["window_id"])
        api("session.close_window", session_id=self.sid, window_id=first["window_id"])
        self.action("code_project_open", cwd=str(self.repo))
        view = api("session.view", session_id=self.sid)
        self.assertEqual(len(view["windows"]), 2)
        self.assertNotEqual(view["active_window_id"], first["window_id"])

    def test_project_action_opens_floating_picker_and_preserves_original_pane(self):
        before = api("session.view", session_id=self.sid)["windows"][0]
        result = self.action("code_project")
        after = api("session.view", session_id=self.sid)["windows"][0]
        self.assertEqual(tree(after["layers"][0]["layout"]), tree(before["layers"][0]["layout"]))
        floating = next(layer for layer in after["layers"] if layer["kind"] == "floating")
        self.assertEqual(floating["blocks"][0]["block_id"], result["block_ids"][0])
        wait_for(lambda: screen(self.sid, result["block_ids"][0]),
                 lambda c: "PICKER READY" in c, "picker did not run")
        self.assertEqual((self.root / "picker-args").read_text().splitlines()[0], self.sid)
        api("com.superlogical.terminal.write", session_id=self.sid,
            block_id=result["block_ids"][0], args={"data": "\n"})
        wait_for(lambda: api("session.view", session_id=self.sid)["windows"][0]["layers"],
                 lambda layers: len(layers) == 1,
                 "exiting the picker left its floating terminal open")

    def test_shell_picker_resolves_its_session_from_the_block(self):
        result = rex("do", "--block", self.bid, str(self.config), "--action", "code_project",
                     "--json", env=self.env)
        window = api("session.view", session_id=self.sid)["windows"][0]
        self.assertEqual(window["layers"][-1]["blocks"][0]["block_id"], result["block_ids"][0])


if __name__ == "__main__":
    unittest.main()
