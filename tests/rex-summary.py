#!/usr/bin/env python3
"""The summary strip's naming, Git parsing, reports and layout, and the zsh hook
that reports commands, without a Rex server.

Run: python3 tests/rex-summary.py
"""
import base64
import importlib.util
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("summary", ROOT / "config/rex/summary.py")
summary = importlib.util.module_from_spec(spec)
spec.loader.exec_module(summary)

ZSH_HOOK = ROOT / "config/rex/command-status.zsh"
SGR = re.compile(r"\x1b\[[0-9;]*m")


def plain(line):
    """The text of a line, with its powerline cap and separators as < and >."""
    return SGR.sub("", line).replace(summary.SEPARATOR, ">")


def stamp(seconds_ago):
    """An RFC 3339 time as Rex writes it, with nanoseconds."""
    t = time.time() - seconds_ago
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + f".{int(t % 1 * 1e9):09d}Z"


def drawn(columns=200, **state):
    state.setdefault("label", "Terminal")
    parts, tones = summary.segments(state, time.time())
    return summary.render(parts, tones, columns, state.get("look") or summary.LOOK)


def strip(columns=200, **state):
    """A strip's text, without the fill after its blocks."""
    return plain(drawn(columns, **state)).rstrip()


def block(look, name, tone=None):
    """The SGR that starts a block in a look's colours, or a tone's."""
    fg, bg = look[name]
    return f"\x1b[0;{fg};{look[tone] if tone else bg}m"


ZSH = {"pid": 10, "name": "zsh", "argv0": "-zsh", "cwd": "/home/u/src/app"}


class Naming(unittest.TestCase):
    def test_programs_are_named_from_rex_process_details(self):
        cases = [
            ({"name": ".claude-wrapped", "argv0": "claude"}, "claude"),
            ({"name": ".man-wrapped", "argv0": "/etc/profiles/per-user/u/bin/man"}, "man"),
            ({"name": "yazi", "argv0": "/nix/store/x-yazi-26.9.1/bin/yazi"}, "yazi"),
            ({"name": "coreutils", "argv0": "sleep"}, "sleep"),
            ({"name": "zsh", "argv0": "-zsh"}, None),
            ({"name": "bash", "argv0": "/nix/store/x-bash/bin/sh"}, None),
            ({"name": "python3.14", "argv0": "python3"}, "python"),
            ({"name": "node", "argv0": "node", "script": "/p/app/server.js"}, "node server.js"),
            ({"name": "node", "argv0": "node", "script": "/p/app/src/index.js"}, "node src/index.js"),
            ({"name": "node", "argv0": "node", "script": "/p/node_modules/.bin/vite"}, "vite"),
            ({"name": "node", "argv0": "node",
              "script": "/nix/store/h-pnpm/lib/node_modules/pnpm/bin/pnpm.cjs"}, "pnpm"),
            ({"name": "bash", "argv0": "bash", "script": "/nix/store/h-picker/bin/session-picker"},
             "session-picker"),
            # A process title, as npm sets, is cut to its leading words.
            ({"name": "node", "argv0": "npm run dev"}, "npm run dev"),
            ({"name": "node", "argv0": "npm run deploy --token=secret"}, "npm run deploy"),
        ]
        for fg, expected in cases:
            with self.subTest(fg=fg):
                self.assertEqual(summary.program(fg), expected)

    def test_leading_words_leave_out_what_can_hold_secrets(self):
        cases = [("npm run dev", "npm run dev"), ("cargo test --release", "cargo test"),
                 ("FOO=bar npm test", "npm test"), ("ssh thom@box", "ssh"),
                 ("curl https://x.example/y", "curl"), ("./scripts/up.sh --yes", "up.sh"),
                 ("docker compose up -d extra", "docker compose up")]
        for text, expected in cases:
            with self.subTest(text=text):
                self.assertEqual(summary.leading(text), expected)

    def test_a_shells_report_names_and_times_the_command_it_runs(self):
        npm = {"pid": 11, "name": "node", "argv0": "npm run dev", "cwd": ZSH["cwd"]}
        records = [{"id": "command", "state": "working", "app": "pnpm", "title": "pnpm dev",
                    "updated_at": stamp(125), "owner": {"pid": 10, "name": "zsh"}}]
        line = strip(process={"foreground": npm, "ancestors": [ZSH], "home": "/home/u"},
                     report={"records": records})
        self.assertEqual(line, " pnpm dev > ~/src/app > 2m >")

    def test_an_idle_shell_shows_its_label_and_last_command(self):
        records = [{"id": "command", "state": "error", "title": "npm test", "msg": "exit 1",
                    "updated_at": stamp(3), "owner": {"pid": 10, "name": "zsh"}}]
        line = strip(label="Terminal 2", process={"foreground": ZSH, "child": ZSH, "home": "/home/u"},
                     report={"records": records})
        self.assertEqual(line, " Terminal 2 > ~/src/app > ✗ error > npm test: exit 1 >")

    def test_a_programs_own_report_is_its_status(self):
        claude = {"pid": 20, "name": ".claude-wrapped", "argv0": "claude", "cwd": "/w"}
        records = [{"state": "blocked", "kind": "permission", "app": "claude-code",
                    "updated_at": stamp(1), "owner": {"pid": 20, "name": ".claude-wrapped"}}]
        report = {"records": records, "alerts": {"status": True},
                  "title": {"title": "Summary row", "owner": {"pid": 20}}}
        line = drawn(label="Claude", process={"foreground": claude}, report=report)
        self.assertEqual(plain(line).rstrip(), " claude > /w > ▲ needs permission > Summary row >")
        # Waiting for someone unseen turns the name red, and waiting turns the status red.
        self.assertIn(block(summary.LOOK, "identity", "red") + " \x1b[1mclaude", line)
        self.assertIn(block(summary.LOOK, "activity", "red") + " \x1b[1m▲", line)

    def test_unseen_alerts_show_their_text(self):
        line = drawn(process={"foreground": ZSH},
                     report={"alerts": {"notification": {"title": "", "body": "Build finished"}}})
        self.assertTrue(plain(line).startswith(f" Terminal  {summary.BELL} Build finished >"), plain(line))
        self.assertIn(block(summary.LOOK, "identity", "purple"), line)
        self.assertIn("bell", strip(process={"foreground": ZSH}, report={"alerts": {"bell": True}}))

    def test_titles_that_repeat_the_program_or_directory_are_left_out(self):
        yazi = {"pid": 30, "name": "yazi", "argv0": "yazi", "cwd": "/w/sub"}
        line = strip(process={"foreground": yazi},
                     report={"title": {"title": "Yazi: sub", "owner": {"pid": 30}}})
        self.assertNotIn("Yazi: sub", line)

    def test_ports_and_progress(self):
        line = strip(process={"foreground": ZSH},
                     report={"ports": [{"port": 5173}, {"port": 5173}, {"port": 24678}],
                             "progress": {"state": "set", "progress": 42}})
        self.assertIn(":5173 :24678", line)
        self.assertIn("42%", line)


class Git(unittest.TestCase):
    STATUS = ("# branch.oid abcdef1234\n# branch.head main\n# branch.upstream origin/main\n"
              "# branch.ab +2 -1\n# stash 3\n1 M. N... 1 1 1 a b staged\n1 .M N... 1 1 1 a b modified\n"
              "1 MM N... 1 1 1 a b both\nu UU N... 1 1 1 1 a b c conflict\n? new\n? newer\n")

    def test_status_is_counted_by_kind(self):
        self.assertEqual(summary.parse_git(self.STATUS),
                         {"branch": "main", "oid": "abcdef1", "ahead": 2, "behind": 1, "staged": 2,
                          "modified": 2, "untracked": 2, "conflicts": 1, "stash": 3})

    def test_segment_shortens_to_the_branch(self):
        info = summary.parse_git(self.STATUS) | {"operation": "rebase"}
        full, short = ("".join(text for text, _ in v) for v in summary.git_segment(info, "B"))
        self.assertEqual(full, "B main rebase =1 $3 !2 +2 ?2 ⇡2 ⇣1")
        self.assertEqual(short, "B main rebase")
        detached = summary.parse_git("# branch.oid 0123456789\n# branch.head (detached)\n")
        self.assertEqual(summary.git_segment(detached | {"operation": None}, "")[0][0][0], "@0123456")

    def test_reads_a_repository(self):
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(["git", "init", "-q", "--initial-branch=trunk", tmp], check=True)
            Path(tmp, "file").write_text("x\n")
            info = summary.git_read(tmp)
            self.assertEqual((info["branch"], info["untracked"], info["operation"]), ("trunk", 1, None))


class Layout(unittest.TestCase):
    def test_narrow_strips_shorten_then_drop_the_least_important(self):
        state = {"label": "Terminal", "process": {"foreground": ZSH, "home": "/home/u"},
                 "git": {"branch": "main", "oid": None, "ahead": 1, "behind": 0, "staged": 0, "modified": 3,
                         "untracked": 0, "conflicts": 0, "stash": 0, "operation": None}}
        wide = strip(**state)
        self.assertEqual(wide, f" Terminal > ~/src/app > {summary.LOOK['branch_symbol']} main !3 ⇡1 >")
        for columns in range(5, len(wide) + 2):
            with self.subTest(columns=columns):
                # The blocks start at the left edge, and the fill reaches the right.
                line = drawn(columns, **state)
                self.assertEqual(summary.width(plain(line)), columns)
                self.assertTrue(line.endswith(f"\x1b[0;{summary.LOOK['fill']}m" + " " * (columns - len(plain(line).rstrip()))
                                              + summary.RESET), repr(line[-40:]))
                self.assertTrue(plain(line).startswith(" T"), plain(line))
        self.assertEqual(strip(24, **state), f" Terminal > {summary.LOOK['branch_symbol']} main >")
        self.assertEqual(strip(10, **state), " Termin… >")

    def test_less_important_segments_go_before_more_important_ones_shorten(self):
        claude = {"pid": 20, "name": "claude", "argv0": "claude", "cwd": "/home/u/src/app"}
        report = {"records": [{"state": "blocked", "kind": "permission", "owner": {"pid": 20}}],
                  "title": {"title": "A long conversation title", "owner": {"pid": 20}}}
        process = {"foreground": claude, "home": "/home/u"}
        look = summary.LOOK | {"truncation_symbol": "…/"}
        # A column short of the whole line, the directory shortens.
        self.assertEqual(strip(69, label="Claude", process=process, report=report, look=look),
                         " claude > …/app > ▲ needs permission > A long conversation title >")
        # The directory and then the title go before the status shortens.
        self.assertEqual(strip(44, label="Claude", process=process, report=report, look=look),
                         " claude > ▲ needs permission >")

    def test_directory_paths_follow_the_prompt(self):
        prompt = summary.PROMPT | {"truncation_symbol": "…/", "substitutions": {"src": "S"}}
        repo = "/home/u/src/github.com/me/.dotfiles"
        cases = [
            # Home is ~, and only the last three directories are kept.
            (("/home/u", "/home/u", None), ["~"]),
            (("/home/u/src/github.com", "/home/u", None), ["~/S/github.com", "…/S/github.com", "…/github.com"]),
            (("/home/u/src/github.com/me", "/home/u", None), ["…/S/github.com/me", "…/github.com/me", "…/me"]),
            # A repository starts the path, after the truncation symbol.
            ((repo, "/home/u", repo), ["…/.dotfiles"]),
            ((repo + "/config/rex", "/home/u", repo), ["…/.dotfiles/config/rex", "…/config/rex", "…/rex"]),
            ((repo + "/a/b/c", "/home/u", repo), ["…/a/b/c", "…/b/c", "…/c"]),
            # Home as a repository is still home.
            (("/home/u/x", "/home/u", "/home/u"), ["~/x", "…/x"]),
            (("/nix/store", "/home/u", None), ["/nix/store", "…/store"]),
            (("/", "/home/u", None), ["/"]),
        ]
        for args, expected in cases:
            with self.subTest(cwd=args[0]):
                self.assertEqual(summary.short_path(*args, prompt), expected)

    def test_the_look_comes_from_starship(self):
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp, "starship.toml")
            config.write_text(
                'palette = "mine"\n[palettes.mine]\ndark = "#010203"\nsky = "#0a0b0c"\ncolor_red = "red"\n'
                '[directory]\ntruncation_length = 2\ntruncation_symbol = "…/"\nstyle = "fg:dark bg:sky"\n'
                '[directory.substitutions]\n"src" = "S"\n'
                '[git_branch]\nsymbol = "G "\nstyle = "bg:bright-green"\n'
                'format = "[[ $symbol $branch ](fg:dark bg:bright-green)]($style)"\n'
                '[nodejs]\nstyle = "bold purple"\n[python]\nstyle = "bg:33"\n'
                '[time]\nformat = "[[ $time ](fg:sky bg:dark)]($style)"\n')
            old = os.environ.get("STARSHIP_CONFIG")
            os.environ["STARSHIP_CONFIG"] = str(config)
            try:
                look = summary.prompt_look()
                self.assertEqual({key: look[key] for key in summary.PROMPT},
                                 {"truncation_length": 2, "truncate_to_repo": True, "truncation_symbol": "…/",
                                  "home_symbol": "~", "substitutions": {"src": "S"}})
                self.assertEqual(look["directory"], ("38;2;1;2;3", "48;2;10;11;12"))
                self.assertEqual(look["git"], ("38;2;1;2;3", "102"))
                self.assertEqual(look["branch_symbol"], "G")
                # The time's block fills the strip, and is its terminal's background.
                self.assertEqual(look["fill"], "48;2;1;2;3")
                self.assertEqual(summary.as_hex(look["fill"]), "#010203")
                self.assertIsNone(summary.as_hex("42"))
                # A module without a background leaves the block to the next module, then the default.
                self.assertEqual(look["activity"], (summary.LOOK["activity"][0], "48;5;33"))
                self.assertEqual(look["identity"], summary.LOOK["identity"])
                self.assertEqual((look["red"], look["green"]), ("41", summary.LOOK["green"]))
                os.environ["STARSHIP_CONFIG"] = str(Path(tmp, "missing.toml"))
                self.assertEqual(summary.prompt_look(), summary.LOOK)
            finally:
                if old is None:
                    os.environ.pop("STARSHIP_CONFIG")
                else:
                    os.environ["STARSHIP_CONFIG"] = old


class Fitting(unittest.TestCase):
    # A 4K monitor: 73 rows of 19 px fill .97 of a window about 1430 px tall.
    MONITOR = {"height": .97, "rows": 73, "cell": 19}
    # A laptop: 38 rows of 20 px fill the same share of about 780 px.
    LAPTOP = {"height": .97, "rows": 38, "cell": 20}

    def test_a_strip_holds_one_row_and_padding_on_any_screen(self):
        for screen in (self.MONITOR, self.LAPTOP):
            with self.subTest(screen=screen):
                window = screen["rows"] * screen["cell"] / screen["height"]
                rows = summary.strip_height(screen) * window / screen["cell"]
                # A row, padding above and below it, and a little to spare.
                self.assertTrue(1.55 < rows < 1.7, rows)
        self.assertEqual(summary.strip_height(self.MONITOR), .0217)
        self.assertEqual(summary.strip_height(self.LAPTOP), .0408)

    def test_strips_refit_only_when_a_row_fits_them_badly(self):
        needed = summary.strip_height(self.LAPTOP)
        for strip, expected in [(needed, None), (needed * .96, None), (needed * 1.05, None),
                                (.015, needed), (needed * 1.15, needed)]:
            with self.subTest(strip=strip):
                self.assertEqual(summary.refit(self.LAPTOP | {"strip": strip}), expected)
        # Without a screen's measurement, or in a tiny window, strips stay.
        self.assertIsNone(summary.refit(False))
        self.assertIsNone(summary.refit(self.LAPTOP | {"strip": .015, "rows": 0}))
        self.assertIsNone(summary.refit({"strip": .015, "height": .97, "rows": 3, "cell": 20}))


class Directory(unittest.TestCase):
    def test_counts_visible_entries_and_sizes_everything(self):
        with tempfile.TemporaryDirectory() as tmp:
            for name in ["a", "b", ".hidden"]:
                Path(tmp, name).mkdir()
            Path(tmp, "a", "big").write_bytes(b"x" * 100_000)
            Path(tmp, "file").write_text("x")
            self.assertEqual(summary.entries(tmp), (2, 1))
            used, complete = summary.disk_usage(tmp, time.monotonic() + 5)
            self.assertTrue(complete)
            self.assertGreaterEqual(used, 100_000)
            self.assertFalse(summary.disk_usage(tmp, time.monotonic() - 1)[1], "out of time is partial")

    def test_measures_in_a_thread_and_follows_a_move(self):
        with tempfile.TemporaryDirectory() as tmp:
            first, second = Path(tmp, "first"), Path(tmp, "second")
            first.mkdir()
            second.mkdir()
            Path(second, "one").write_text("1")
            read, wake = os.pipe()
            directory = summary.Directory(wake)
            directory.refresh(str(first))
            directory.refresh(str(second))  # Moved while the first is measured.
            os.read(read, 1)
            deadline = time.monotonic() + 5
            while directory.busy and time.monotonic() < deadline:
                time.sleep(.01)
            self.assertEqual((directory.path, directory.measure["files"]), (str(second), 1))
            self.assertEqual(plain(summary.directory_segment(directory.measure)[0][0][0])[:15],
                             "0 dirs, 1 file,")


class ZshHook(unittest.TestCase):
    def run_zsh(self, script, block="block:test"):
        env = {"PATH": os.environ["PATH"], "HOME": os.environ.get("HOME", "/tmp")}
        if block:
            env["REX_BLOCK"] = block
        return subprocess.run(["zsh", "-f", "-c", f"source {ZSH_HOOK}\n{script}"], env=env,
                              capture_output=True, text=True, check=True).stdout

    def reports(self, out):
        result = []
        for body in re.findall(r"\x1b\]7501;(.*?)\x1b\\", out):
            fields = dict(field.split("=", 1) for field in body.split(":"))
            for key in ("title", "msg"):
                if key in fields:
                    fields[key] = base64.b64decode(fields[key]).decode()
            result.append(fields)
        return result

    def test_reports_a_failure_with_its_leading_words(self):
        out = self.run_zsh('_rex_command_preexec "FOO=1 npm test --watch"; false; _rex_command_precmd')
        self.assertEqual(self.reports(out), [
            {"state": "working", "app": "npm", "id": "command", "title": "npm test"},
            {"state": "error", "app": "npm", "id": "command", "title": "npm test", "msg": "exit 1"}])

    def test_long_runs_finish_quick_ones_and_interrupts_clear(self):
        out = self.run_zsh('_rex_command_preexec make; _rex_command_started=$((EPOCHSECONDS - 12)); '
                           'true; _rex_command_precmd\n'
                           '_rex_command_preexec ls; true; _rex_command_precmd\n'
                           '_rex_command_preexec "sleep 9"; (exit 130); _rex_command_precmd')
        self.assertEqual([r["state"] for r in self.reports(out)],
                         ["working", "done", "working", "clear", "working", "clear"])

    def test_inactive_outside_rex(self):
        self.assertEqual(self.run_zsh('print -r ${+functions[_rex_command_preexec]}', block=None), "0\n")


if __name__ == "__main__":
    unittest.main()
