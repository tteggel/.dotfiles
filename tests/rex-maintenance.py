#!/usr/bin/env python3
"""Host update/restart regressions; Git is real, host-changing tools isolated."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
GIT = shutil.which("git")
BASH = shutil.which("bash")
HOST_COMMAND = r'''
import json, os, pathlib, subprocess, sys
home = pathlib.Path(os.environ["HOME"])
repo = home / "src/github.com/tteggel/.dotfiles"
name, args = pathlib.Path(sys.argv[0]).name, sys.argv[1:]
with (home / "calls.jsonl").open("a") as log:
    log.write(json.dumps([name, *args]) + "\n")
if name == "nix" and args[:2] == ["flake", "update"]:
    if not os.environ.get("INPUTS_CURRENT"):
        (pathlib.Path(args[args.index("--flake") + 1]) / "flake.lock").write_text('{"updated":true}\n')
elif name == "sudo":
    os.execv(str(home / "bin" / args[0]), args)
elif name in ("nixos-rebuild", "home-manager"):
    sys.exit(12 if os.environ.get("FAIL_SWITCH") else 0)
elif name == "systemctl" and args == ["--user", "cat", "rex.service"]:
    if os.environ.get("NO_REX_UNIT"):
        sys.exit(1)
    print("[Service]\nExecStart=rex server run")
elif name == "systemctl" and "is-active" in args:
    sys.exit(0 if (home / "managed").exists() else 3)
elif name == "systemctl" and args == ["--user", "restart", "rex.service"]:
    # A legacy server must be stopped before systemd can acquire its socket.
    assert (home / "managed").exists() or not (home / "running").exists()
    (home / "managed").touch()
    (home / "running").write_text("new")
elif name == "rex" and args == ["version"]:
    print("rex " + os.environ.get("REX_INSTALLED", "new") + "\ncommit: test")
elif name == "rex" and args == ["--autostart=false", "server", "status"]:
    if not (home / "running").exists():
        sys.exit(1)
    print("pid: 4242\nversion: " + (home / "running").read_text())
elif name == "rex" and args == ["--autostart=false", "server", "stop"]:
    assert not (home / "managed").exists(), "managed servers must be stopped by systemd"
    (home / "running").unlink()
elif name == "rex" and args == ["--autostart=false", "config", "reload"]:
    if os.environ.get("FAIL_REX_RELOAD"): sys.exit(4)
    (home / "wsl-reloaded").touch()
elif name == "rex-server.exe" and args == ["--autostart=false", "server", "status"]:
    sys.exit(0 if (home / "windows-running").exists() else 1)
elif name == "rex-server.exe" and args == ["--autostart=false", "config", "reload"]:
    if os.environ.get("FAIL_WINDOWS_SERVER_RELOAD"): sys.exit(6)
    (home / "windows-reloaded").touch()
elif name == "rex" and args == ["--autostart=false", "client", "list", "--json"]:
    clients = []
    for ident, kind, platform, state in [
        ("win-a", "app", "windows", "connected"), ("win-b", "app", "windows", "connected"),
        ("gone", "app", "windows", "lost"), ("linux", "app", "linux", "connected"),
        ("cli", "cli", "windows", "connected"), ("aux", "app", "windows", "connected")]:
        if os.environ.get("NO_WINDOWS_CLIENTS") and ident in ("win-a", "win-b"): continue
        clients.append({"client_id": "client:" + ident,
            "info": {"kind": kind, "platform": platform, "name": "rex", "version": "test"},
            "principal": {"kind": "peer", "transport": "unix", "display": "test"},
            "connected_at": "2026-12-04T00:00:00Z", "connection_state": state})
    print(json.dumps({"clients": clients}))
elif name == "rex" and args[:3] == ["--autostart=false", "client", "inspect"]:
    assert args[3] in ("client:win-a", "client:win-b", "client:aux") and args[4:] == ["--json"], args
    print(json.dumps({"client": {"client_id": args[3],
        "info": {"kind": "app", "platform": "windows", "name": "rex", "version": "test"},
        "principal": {"kind": "peer", "transport": "unix", "display": "test"},
        "connected_at": "2026-12-04T00:00:00Z", "connection_state": "connected"},
        "actions": None if args[3] == "client:aux" else [{"name": "client.config.reload",
            "kind": "client", "title": "Reload Config", "category": "View"}]}))
elif name == "rex" and args[:2] == ["--autostart=false", "--client"]:
    assert args[2] in ("client:win-a", "client:win-b"), args
    assert args[3:] == ["do", "client.config.reload"], args
    if args[2] == "client:win-a" and os.environ.get("FAIL_CLIENT_RELOAD"): sys.exit(5)
    (home / (args[2].replace(":", "-") + "-reloaded")).touch()
elif name == "systemd-run":
    git = os.environ["TEST_GIT"]
    def revision(ref):
        return subprocess.check_output([git, "-C", str(repo), "rev-parse", ref], text=True).strip()
    (home / "job.json").write_text(json.dumps({"args":args,
        "head":revision("HEAD"), "pushed":revision("refs/remotes/origin/master")}))
else:
    sys.exit("Unexpected host command: " + repr([name, *args]))
'''


class Maintenance(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="rex-maintenance-test-")
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name)
        self.repo = self.home / "src/github.com/tteggel/.dotfiles"
        self.repo.mkdir(parents=True)
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.env = dict(os.environ, HOME=str(self.home), PATH=str(self.bin),
                        GIT_CONFIG_NOSYSTEM="1", TEST_GIT=GIT)
        for name in ("nix", "sudo", "nixos-rebuild", "home-manager", "systemctl", "systemd-run", "rex", "rex-server.exe"):
            command = self.bin / name
            command.write_text(f"#!{sys.executable}\n" + HOST_COMMAND)
            command.chmod(0o755)
        for name in ("git", "jq", "bash", "sed"):
            (self.bin / name).symlink_to(shutil.which(name))
        (self.repo / "scripts").mkdir()
        for script in ("rebuild-system.sh", "restart-rex.sh"):
            shutil.copyfile(SCRIPTS / script, self.repo / "scripts" / script)
        for path in ("flake.lock", "home/entire-plugins.json"):
            f = self.repo / path
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text("{}\n")
        self.git("init", "--initial-branch=master")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("add", ".")
        self.git("commit", "-m", "Initial pins")
        subprocess.run([GIT, "init", "--bare", str(self.home / "origin")], check=True,
                       env=self.env, capture_output=True)
        self.git("remote", "add", "origin", str(self.home / "origin"))
        self.git("push", "-u", "origin", "master")

    def git(self, *args):
        return subprocess.check_output([GIT, "-C", str(self.repo), *args],
                                       env=self.env, text=True, stderr=subprocess.DEVNULL).strip()

    def run_script(self, name, *args, **env):
        script = SCRIPTS / name
        self.assertTrue(script.exists(), f"Missing maintenance entry point: {name}")
        if name == "reload-rex.sh" and not args:
            # Never reach the real Windows install from the isolated suite.
            args = (str(self.home / "no-windows-install"),)
        return subprocess.run([BASH, str(script), *args], env=self.env | env,
                              capture_output=True, text=True)

    def server(self, version, managed=True):
        (self.home / "running").write_text(version)
        if managed:
            (self.home / "managed").touch()

    def test_update_finishes_pushing_before_requesting_detached_restart(self):
        self.server("old")
        result = self.run_script("update-system.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / "job.json").exists(), "successful update did not request restart")
        job = json.loads((self.home / "job.json").read_text())
        self.assertEqual(job["head"], job["pushed"], "restart was requested before the push finished")
        self.assertIn("--user", job["args"])
        self.assertTrue(any(arg.startswith("--on-active=") for arg in job["args"]),
                        "restart must be delayed in an independent unit")
        self.assertEqual(job["args"][-2:], [str(self.repo / "scripts/restart-rex.sh"), "--now"])
        calls = [json.loads(line) for line in (self.home / "calls.jsonl").read_text().splitlines()]
        updates = [call for call in calls if call[:3] == ["nix", "flake", "update"]]
        self.assertEqual(updates, [["nix", "flake", "update", "--flake", str(self.repo)]])

    def test_current_pins_still_restart_a_stale_server(self):
        self.server("old")
        result = self.run_script("update-system.sh", INPUTS_CURRENT="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / "job.json").exists(), "a stale server was left running")

    def test_update_leaves_unrelated_staged_files_out_of_the_push(self):
        (self.repo / "notes").write_text("work in progress")
        self.git("add", "notes")
        result = self.run_script("update-system.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.git("diff", "--name-only", "HEAD~", "origin/master"), "flake.lock")
        self.assertEqual(self.git("diff", "--cached", "--name-only"), "notes")

    def test_update_leaves_a_current_server_running(self):
        self.server("new")
        result = self.run_script("update-system.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.home / "job.json").exists(), "Rex restarted without a new server")

    def test_rebuild_restarts_rex_only_for_a_new_server(self):
        self.server("new")
        result = self.run_script("rebuild-system.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.home / "job.json").exists(), "Rex restarted without a new server")
        result = self.run_script("rebuild-system.sh", REX_INSTALLED="newer")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / "job.json").exists(), "rebuild left the old server running")

    def test_current_unmanaged_server_is_still_handed_to_systemd(self):
        self.server("new", managed=False)
        result = self.run_script("rebuild-system.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / "job.json").exists(), "legacy server was never handed over")

    def test_rebuild_without_a_running_server_restarts_nothing(self):
        result = self.run_script("rebuild-system.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.home / "job.json").exists())

    def test_failed_push_does_not_restart_rex(self):
        self.server("old")
        self.git("remote", "set-url", "origin", str(self.home / "missing-origin"))
        result = self.run_script("update-system.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.home / "job.json").exists())

    def test_failed_rebuild_does_not_restart_rex(self):
        self.server("old")
        result = self.run_script("update-system.sh", FAIL_SWITCH="1")
        self.assertEqual(result.returncode, 12, result.stderr)
        self.assertFalse((self.home / "job.json").exists())

    def test_update_uses_the_shared_rebuild_entry_point(self):
        (self.repo / "scripts/rebuild-system.sh").write_text("exit 23\n")
        result = self.run_script("update-system.sh")
        self.assertEqual(result.returncode, 23, result.stderr)
        self.assertFalse((self.home / "job.json").exists())

    def test_reload_refreshes_wsl_then_each_connected_windows_app(self):
        (self.home / "running").touch()
        result = self.run_script("reload-rex.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / "wsl-reloaded").exists())
        for client in ("win-a", "win-b"):
            self.assertTrue((self.home / f"client-{client}-reloaded").exists())
        calls = [json.loads(line) for line in (self.home / "calls.jsonl").read_text().splitlines()]
        self.assertEqual(calls, [
            ["rex", "--autostart=false", "server", "status"],
            ["rex", "--autostart=false", "config", "reload"],
            ["rex", "--autostart=false", "client", "list", "--json"],
            ["rex", "--autostart=false", "client", "inspect", "client:win-a", "--json"],
            ["rex", "--autostart=false", "--client", "client:win-a", "do", "client.config.reload"],
            ["rex", "--autostart=false", "client", "inspect", "client:win-b", "--json"],
            ["rex", "--autostart=false", "--client", "client:win-b", "do", "client.config.reload"],
            ["rex", "--autostart=false", "client", "inspect", "client:aux", "--json"],
        ])

    def test_reload_does_not_start_a_closed_rex_server(self):
        result = self.run_script("reload-rex.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.home / "calls.jsonl").read_text().count("\n"), 1)
        self.assertFalse((self.home / "wsl-reloaded").exists())

    def test_reload_refreshes_windows_server_before_app_shortcuts(self):
        self.server("new")
        (self.home / "windows-running").touch()
        result = self.run_script("reload-rex.sh", str(self.bin / "rex-server.exe"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / "windows-reloaded").exists(),
                        "Windows server still serves its stale session.switch binding")
        calls = [json.loads(line) for line in (self.home / "calls.jsonl").read_text().splitlines()]
        native_reload = calls.index(["rex-server.exe", "--autostart=false", "config", "reload"])
        app_reload = calls.index(["rex", "--autostart=false", "--client", "client:win-a",
                                  "do", "client.config.reload"])
        self.assertLess(native_reload, app_reload)

    def test_reload_refreshes_windows_server_even_when_wsl_server_is_closed(self):
        (self.home / "windows-running").touch()
        result = self.run_script("reload-rex.sh", str(self.bin / "rex-server.exe"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / "windows-reloaded").exists())
        self.assertFalse((self.home / "wsl-reloaded").exists())

    def test_reload_leaves_a_closed_windows_server_closed(self):
        self.server("new")
        result = self.run_script("reload-rex.sh", str(self.bin / "rex-server.exe"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.home / "windows-reloaded").exists())
        self.assertTrue((self.home / "wsl-reloaded").exists())

    def test_failed_windows_server_reload_warns_and_continues(self):
        self.server("new")
        (self.home / "windows-running").touch()
        result = self.run_script("reload-rex.sh", str(self.bin / "rex-server.exe"),
                                 FAIL_WINDOWS_SERVER_RELOAD="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Windows Rex server", result.stderr)
        self.assertTrue((self.home / "wsl-reloaded").exists())
        self.assertTrue((self.home / "client-win-a-reloaded").exists())

    def test_reload_without_windows_apps_still_refreshes_wsl(self):
        (self.home / "running").touch()
        result = self.run_script("reload-rex.sh", NO_WINDOWS_CLIENTS="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / "wsl-reloaded").exists())
        self.assertFalse((self.home / "client-win-a-reloaded").exists())

    def test_failed_wsl_reload_warns_and_still_refreshes_windows(self):
        (self.home / "running").touch()
        result = self.run_script("reload-rex.sh", FAIL_REX_RELOAD="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("WSL", result.stderr)
        self.assertFalse((self.home / "wsl-reloaded").exists())
        self.assertTrue((self.home / "client-win-a-reloaded").exists())

    def test_failed_windows_reload_warns_and_continues_to_other_apps(self):
        (self.home / "running").touch()
        result = self.run_script("reload-rex.sh", FAIL_CLIENT_RELOAD="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("client:win-a", result.stderr)
        self.assertTrue((self.home / "client-win-b-reloaded").exists())

    def test_first_restart_hands_legacy_server_to_systemd(self):
        self.server("old", managed=False)
        result = self.run_script("restart-rex.sh", "--now")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.home / "managed").exists())
        self.assertEqual((self.home / "running").read_text(), "new")

    def test_managed_restart_uses_systemd_for_stop_and_start(self):
        self.server("old")
        result = self.run_script("restart-rex.sh", "--now")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.home / "running").read_text(), "new")

    def test_missing_unit_does_not_stop_legacy_server(self):
        self.server("old", managed=False)
        result = self.run_script("restart-rex.sh", NO_REX_UNIT="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.home / "job.json").exists())
        result = self.run_script("restart-rex.sh", "--now", NO_REX_UNIT="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.home / "running").read_text(), "old")


if __name__ == "__main__":
    unittest.main()
