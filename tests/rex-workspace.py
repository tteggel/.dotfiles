#!/usr/bin/env python3
"""Behavioral regressions against a running Rex server; only disposable sessions.

Run: python3 tests/rex-workspace.py
"""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

CONFIG = Path(__file__).resolve().parents[1] / "config/rex/init.lua"
PROBE = "import os,tty;tty.setraw(0);print('LIVE TOOL READY\\r',flush=True)\nwhile True: os.read(0,4096)"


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
        self.env = dict(os.environ, REX_WORKSPACE_STATE=self.tmp.name + "/state.json",
                        REX_WORKSPACE_SUMMARY=str(CONFIG.with_name("summary.py")))
        self.repo = Path(self.tmp.name) / "repo"
        self.repo.mkdir()
        def tool(label):
            return pane(label, str(self.repo))
        layout = split("horizontal", .55,
                       split("vertical", .5, tool("Claude"), tool("Codex")),
                       split("vertical", .97, tool("Git"),
                             split("vertical", .5, tool("Yazi"), tool("Terminal"))))
        result = api("session.create", label="rex-layout-regression",
                     initial_windows=[{"window_label": "disposable", "layout": layout}])
        self.sid = result["session_id"]
        self.ids = self.placed()
        self.pids = {label: api("com.superlogical.terminal.process", session_id=self.sid,
                               block_id=bid, args={})["child"]["pid"]
                     for label, bid in self.ids.items()}

    def tearDown(self):
        api("session.destroy", session_id=self.sid)
        self.tmp.cleanup()

    def window(self):
        return api("session.view", session_id=self.sid)["windows"][0]

    def placed(self):
        return {b["label"]: b["block_id"] for l in self.window()["layers"] for b in l["blocks"]}

    def action(self, name, label="Terminal", **args):
        bid = self.placed()[label]
        return rex("do", "-s", self.sid, "-b", bid, str(CONFIG), "--action", name,
                   "--args", json.dumps(args), "--json", env=self.env)

    def fingerprint(self):
        return tree(self.window()["layers"][0]["layout"])

    def assert_alive(self):
        for label, bid in self.ids.items():
            p = api("com.superlogical.terminal.process", session_id=self.sid, block_id=bid, args={})
            self.assertEqual(p["child"]["pid"], self.pids[label])
            self.assertIsNone(p["last_exit"])

    def test_resize_round_trip_including_limits(self):
        self.action("code_tool_git", "Git")
        before = self.fingerprint()
        for _ in range(25):
            self.action("workspace_resize", grow=True)
        for _ in range(25):
            self.action("workspace_resize", grow=False)
        self.assertEqual(self.fingerprint(), before,
                         "opposite resize steps must restore every original divider")
        self.assert_alive()

    def test_move_round_trip_at_edges(self):
        self.action("code_tool_git", "Git")
        for label, forward, back in [("Claude", "right", "left"),
                                     ("Terminal", "up", "down"),
                                     ("Yazi", "left", "right")]:
            with self.subTest(label=label, forward=forward):
                before = self.fingerprint()
                for _ in range(4):
                    self.action("workspace_move", label, direction=forward)
                for _ in range(4):
                    self.action("workspace_move", label, direction=back)
                self.assertEqual(self.fingerprint(), before)
        self.assert_alive()

    def test_collapsed_tools_have_summaries_and_keep_processes(self):
        self.action("code_tool_git", "Git")
        placed = self.placed()
        self.assertNotEqual(placed["Yazi"], self.ids["Yazi"],
                            "collapsed content should be replaced by a summary")
        self.assertNotEqual(placed["Terminal"], self.ids["Terminal"])
        for label in ["Yazi", "Terminal"]:
            wait_for(lambda: screen(self.sid, placed[label]),
                     lambda content: label in content and self.repo.name in content,
                     f"{label} summary never displayed its directory")
        self.action("code_tool_yazi", "Git")
        self.assertEqual(self.placed()["Yazi"], self.ids["Yazi"])
        self.assert_alive()

    def test_focus_does_not_erase_manual_heights(self):
        self.action("workspace_resize", "Terminal", grow=True)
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
        queued = rex("do", "-s", self.sid, "-e", source, "--args",
                     json.dumps({"config": str(CONFIG)}), "--json", env=self.env)
        self.assertEqual(queued.get("client.setting.autobalance_splits"), {"value": False},
                         "client auto-balancing undoes the accordion during summary swaps")

    def test_rapid_focus_keeps_the_accordion_and_processes(self):
        self.action("code_tool_git", "Git")
        # A single connection avoids process startup delays between key steps.
        source = '''local actions = {}
assert(loadfile(rex.args.config))(function(definition)
  actions[definition.name] = definition.run
end)
for _ = 1, 8 do
  for _, direction in ipairs({ "down", "down", "up", "up" }) do
    local window = assert(rex.session.view{}).windows[1]
    actions.workspace_focus({ session_id = rex.session_id,
      block_id = window.focused_block_id }, { direction = direction })
  end
end
return true
'''
        rex("do", "-s", self.sid, "-e", source, "--args",
            json.dumps({"config": str(CONFIG)}), "--json", env=self.env)
        placed = self.placed()
        r = rects(self.window()["layers"][0]["layout"])
        self.assertEqual(placed["Git"], self.ids["Git"])
        for label, height in [("Git", .97), ("Yazi", .015), ("Terminal", .015)]:
            self.assertAlmostEqual(r[placed[label]][3], height)
        self.assertNotEqual(placed["Yazi"], self.ids["Yazi"])
        self.assertNotEqual(placed["Terminal"], self.ids["Terminal"])
        self.assert_alive()

    def test_queued_focus_resolves_replaced_live_and_summary_blocks(self):
        self.action("code_tool_git", "Git")
        stale = {"Git": self.placed()["Git"], "Yazi": self.placed()["Yazi"]}
        self.action("code_tool_yazi", "Git")
        # Both IDs have now been detached by an earlier key's expansion.
        for label, target in [("Git", "Yazi"), ("Yazi", "Terminal")]:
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
        self.assertEqual(self.window()["focused_block_id"], self.ids["Yazi"])
        r = rects(self.window()["layers"][0]["layout"])
        self.assertAlmostEqual(r[self.ids["Yazi"]][3], .97)
        self.assert_alive()

    def test_entering_the_tools_returns_to_the_last_open_split(self):
        self.action("code_tool_yazi", "Git")
        self.action("workspace_resize", "Terminal", grow=True)
        before = self.fingerprint()
        self.action("workspace_focus", "Yazi", direction="left")
        self.action("workspace_focus", "Codex", direction="right")
        self.assertEqual(self.window()["focused_block_id"], self.ids["Yazi"],
                         "the open Terminal split is nearer, but Yazi was the tool left")
        self.assertEqual(self.fingerprint(), before)

    def test_growing_collapsed_tool_opens_a_split(self):
        self.action("code_tool_git", "Git")
        self.action("workspace_resize", grow=True)
        r = rects(self.window()["layers"][0]["layout"])
        self.assertAlmostEqual(r[self.ids["Terminal"]][3], .065)
        self.assertAlmostEqual(r[self.ids["Git"]][3], .92)
        self.action("workspace_focus", "Git", direction="down")
        r = rects(self.window()["layers"][0]["layout"])
        self.assertAlmostEqual(r[self.ids["Terminal"]][3], .065,
                               msg="opening Yazi must preserve the Terminal split")
        self.assertAlmostEqual(r[self.ids["Yazi"]][3], .92)
        self.assert_alive()

    def test_shrink_grow_round_trip_and_agent_limits(self):
        self.action("code_tool_git", "Git")
        for label in ["Git", "Claude"]:
            with self.subTest(label=label):
                before = self.fingerprint()
                for _ in range(25):
                    self.action("workspace_resize", label, grow=False)
                for _ in range(25):
                    self.action("workspace_resize", label, grow=True)
                self.assertEqual(self.fingerprint(), before)
        self.assert_alive()

    def test_summary_is_one_line_with_live_git_status(self):
        subprocess.run(["git", "init", "--initial-branch=summary-test", str(self.repo)],
                       check=True, capture_output=True)
        (self.repo / "changed.txt").write_text("untracked\n")
        self.action("code_tool_git", "Git")
        bid = self.placed()["Yazi"]
        content = wait_for(lambda: screen(self.sid, bid, trim=True),
                           lambda c: "summary-test" in c and "1 changed" in c,
                           "missing Git summary")
        self.assertEqual(len([line for line in content.splitlines() if line.strip()]), 1)
        (self.repo / "another.txt").write_text("also untracked\n")
        # Git is re-read every five seconds while the summary shows.
        wait_for(lambda: screen(self.sid, bid, trim=True), lambda c: "2 changed" in c,
                 "Git summary did not refresh", tries=80)

    def test_hidden_summary_does_no_periodic_work(self):
        self.action("code_tool_git", "Git")
        summary = self.placed()["Yazi"]
        pid = api("com.superlogical.terminal.process", session_id=self.sid,
                  block_id=summary, args={})["child"]["pid"]
        self.action("code_tool_yazi", "Git")
        self.assertEqual(self.placed()["Yazi"], self.ids["Yazi"])

        def reaped_child_cpu():
            # cutime + cstime: CPU used by every child the summary has waited for.
            fields = Path(f"/proc/{pid}/stat").read_text().rpartition(")")[2].split()
            return int(fields[13]) + int(fields[14])
        time.sleep(1.5)
        before = reaped_child_cpu()
        time.sleep(4)
        self.assertEqual(reaped_child_cpu(), before, "a hidden summary must not poll Rex or Git")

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
        before = self.fingerprint()
        for _ in range(25):
            self.action("workspace_resize_height", "Git", direction="up")
        for _ in range(25):
            self.action("workspace_resize_height", "Git", direction="down")
        self.assertEqual(self.fingerprint(), before)

    def test_native_close_of_summary_closes_hidden_program(self):
        self.action("code_tool_git", "Git")
        api("block.close", session_id=self.sid, block_id=self.placed()["Terminal"])
        wait_for(lambda: api("session.list_blocks", session_id=self.sid)["blocks"],
                 lambda blocks: self.ids["Terminal"] not in {b["block_id"] for b in blocks},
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
                               'fi\nprintf "PICKER READY\\n"\nread -r\n')
        self.picker.chmod(0o755)
        self.env = os.environ | {
            "HOME": str(self.root), "XDG_STATE_HOME": str(self.root / "state"),
            "XDG_DATA_HOME": str(self.root / "data"), "XDG_CACHE_HOME": str(self.root / "cache"),
            "REX_WORKSPACE_STATE": str(self.root / "workspace.json"),
            "REX_WORKSPACE_SUMMARY": str(CONFIG.with_name("summary.py")),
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
      node.block.options.shell = "none"
      node.block.options.command = { "python3", "-u", "-c", %s }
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

    def action(self, name, **args):
        return rex("do", "-s", self.sid, "-b", self.bid, str(self.config), "--action", name,
                   "--args", json.dumps(args), "--json", env=self.env)

    def test_coding_tab_uses_origin_owner_and_repo_and_records_recent(self):
        result = self.action("code_layout", cwd=str(self.repo))
        window = next(w for w in api("session.view", session_id=self.sid)["windows"]
                      if w["window_id"] == result["window_id"])
        self.assertEqual(window["label"], "example-team/example-repo")
        self.assertEqual((self.root / "state/session-picker/recent").read_text().splitlines(),
                         [str(self.repo)])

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
