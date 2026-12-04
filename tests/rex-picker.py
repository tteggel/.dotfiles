#!/usr/bin/env python3
"""Exercise the project picker without contacting GitHub or starting agents."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/session-picker.sh"


class Picker(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="rex-picker-test-")
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name)
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.state = self.home / "state/session-picker"
        self.state.mkdir(parents=True)
        self.project = self.home / "src/github.com/team/project with spaces"
        self.project.mkdir(parents=True)
        self.env = os.environ | {
            "HOME": str(self.home), "XDG_STATE_HOME": str(self.home / "state"),
            "PATH": f"{self.bin}:{os.environ['PATH']}", "REX_BLOCK": "picker-block",
            "TEST_PICK": "recent:" + str(self.project),
        }
        self.stub("fzf", """
import os, pathlib, sys
p = pathlib.Path(os.environ['HOME'])
with (p / 'menus').open('a') as f: f.write(sys.stdin.read())
if os.environ.get('TEST_CANCEL'): sys.exit(130)
print('team/new-repo' if '--prompt=GitHub repo> ' in sys.argv else os.environ['TEST_PICK'])
""")
        self.stub("rex", """
import json, os, pathlib, sys
pathlib.Path(os.environ['HOME'], 'rex-call').write_text(json.dumps(sys.argv[1:]))
""")
        self.stub("zoxide", "pass")
        self.stub("gh", """
import os, pathlib, subprocess, sys
a = sys.argv[1:]
if a[:2] == ['repo', 'list']:
    if os.environ.get('TEST_GH_FAIL'): print('authentication failed', file=sys.stderr); sys.exit(1)
    print('team/new-repo' if len(a) > 2 and a[2] == 'team' else 'me/personal')
elif a == ['org', 'list']: print('team')
elif a[:2] == ['repo', 'clone']:
    subprocess.run(['git', 'clone', os.environ['TEST_CLONE_SOURCE'], a[3]], check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
else: sys.exit('Unexpected gh arguments: ' + repr(a))
""")

    def stub(self, name, source):
        path = self.bin / name
        path.write_text(f"#!{sys.executable}\n" + source)
        path.chmod(0o755)

    def run_picker(self, *args, **env):
        command = ["bash", "-euo", "pipefail", str(SCRIPT), *args]
        if args == ("--pick",): command.extend(["picker-session", "picker-client"])
        return subprocess.run(command,
                              env=self.env | env, text=True, capture_output=True, timeout=15)

    def test_recent_projects_keep_order_skip_missing_and_open_without_path_entry(self):
        older = self.home / "src/github.com/other/older"
        older.mkdir(parents=True)
        (self.state / "recent").write_text(f"{self.project}\n/missing\n{older}\n{self.project}\n")
        result = self.run_picker("--pick")
        self.assertEqual(result.returncode, 0, result.stderr)
        menu = (self.home / "menus").read_text()
        self.assertLess(menu.index(str(self.project)), menu.index(str(older)))
        self.assertEqual(menu.count("recent:" + str(self.project)), 1)
        self.assertNotIn("/missing", menu)
        self.assertIn("team/project with spaces", menu)
        call = json.loads((self.home / "rex-call").read_text())
        self.assertEqual(call, ["--client", "picker-client", "do", "--session", "picker-session",
                               "--block", "picker-block", "code_project_open",
                               "cwd=" + str(self.project), "client_id=picker-client"])

    def test_empty_state_still_offers_github_and_clones_organization_repo(self):
        source = self.home / "source"
        subprocess.run(["git", "init", "-q", str(source)], check=True)
        result = self.run_picker("--pick", TEST_PICK="cmd:clonegh", TEST_CLONE_SOURCE=str(source))
        self.assertEqual(result.returncode, 0, result.stderr)
        menu = (self.home / "menus").read_text()
        self.assertIn("Clone GitHub", menu)
        self.assertIn("me/personal", menu)
        self.assertIn("team/new-repo", menu)
        target = self.home / "src/github.com/team/new-repo"
        self.assertTrue((target / ".git").is_dir())
        self.assertEqual(json.loads((self.home / "rex-call").read_text()),
                         ["--client", "picker-client", "do", "--session", "picker-session",
                          "--block", "picker-block", "code_project_open", "cwd=" + str(target),
                          "client_id=picker-client"])

    def test_existing_github_checkout_is_opened_without_recloning(self):
        target = self.home / "src/github.com/team/new-repo"
        target.mkdir(parents=True)
        result = self.run_picker("--pick", TEST_PICK="cmd:clonegh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("cwd=" + str(target), json.loads((self.home / "rex-call").read_text()))

    def test_cancel_does_not_open_or_record_a_project(self):
        result = self.run_picker("--pick", TEST_CANCEL="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.home / "rex-call").exists())
        self.assertFalse((self.state / "recent").exists())

    def test_github_failure_is_visible_and_opens_no_workspace(self):
        result = self.run_picker("--pick", TEST_PICK="cmd:clonegh", TEST_GH_FAIL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("authentication failed", result.stderr)
        self.assertFalse((self.home / "rex-call").exists())

    def test_record_only_updates_mru_without_opening_picker(self):
        (self.state / "recent").write_text(f"/older\n{self.project}\n")
        result = self.run_picker("--record", str(self.project), REX_BLOCK="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.state / "recent").read_text().splitlines(), [str(self.project), "/older"])
        self.assertFalse((self.home / "menus").exists())
        self.assertFalse((self.home / "rex-call").exists())

    def test_shell_entry_scopes_the_picker_to_its_rex_block(self):
        result = self.run_picker()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads((self.home / "rex-call").read_text()),
                         ["do", "--block", "picker-block", "code_project"])

    def test_shell_entry_outside_rex_leaves_other_sessions_alone(self):
        result = self.run_picker(REX_BLOCK="")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Rex terminal", result.stderr)
        self.assertFalse((self.home / "rex-call").exists())
        self.assertFalse((self.home / "menus").exists())


if __name__ == "__main__":
    unittest.main()
