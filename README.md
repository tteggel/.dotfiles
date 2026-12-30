# .dotfiles

A single minimal `seed.wsl` is published from every push to `master`. Importing it
gives you a tiny NixOS-WSL bootstrap that, on first interactive login, asks
which identity to take and switches to it with `nixos-rebuild switch`.

## Install (NixOS-WSL)

From Windows PowerShell with GitHub CLI installed and authenticated, verify the
release before importing it. The first attested release will come from the
updated build workflow.
```powershell
$tarball = "$env:USERPROFILE\Downloads\seed.wsl"
Invoke-WebRequest -Uri "https://github.com/tteggel/.dotfiles/releases/latest/download/seed.wsl" -OutFile $tarball
gh attestation verify $tarball --repo tteggel/.dotfiles --signer-workflow tteggel/.dotfiles/.github/workflows/build.yml --source-ref refs/heads/master
if ($LASTEXITCODE -ne 0) { throw "Installer verification failed" }
wsl --import thixos "$env:USERPROFILE\WSL\thixos" $tarball
wsl -d thixos
# → at the prompt, type `t` for thixos or `y` for yoloixos (YOLO to confirm)
# → seed stages the chosen config and terminates the distro
wsl -d thixos
# → boots into the chosen identity; init-gh / init-yolo completes setup
```

## Work repositories

Repositories under `~/src/github.com/bookcreator/` and `~/src/github.com/KamiHQ/`
(`home/work.nix`) are work:

- The Rex coding workspace uses Cursor's CLI in place of Codex, on the work
  Cursor login.
- The `claude` wrapper picks the Claude login by the directory it starts in. Work
  repositories use the work login in `~/.claude-work`. Everything else uses the
  personal login in `~/.claude-personal`. `CLAUDE_PROFILE=work` or `=personal`
  overrides the choice.
- Neither login uses `~/.claude`. Cursor always reads the skills, hooks and
  permissions in there, so it stays empty.
- The wrapper refuses a profile that is logged in with the other profile's
  account. It recognises the work account by its SHA-256 hash, so the address
  stays out of this repository. `claude auth logout` still runs, to clear a wrong
  login.
- Git commits there use the work email.

Log in once per profile: start `claude` in a work repository and in another
repository, and run `cursor-agent login`. Cursor reads `AGENTS.md` and
`.cursor/rules`. Claude uses `AGENTS.md` when the project has no `CLAUDE.md`
or `CLAUDE.local.md`.

## Architecture

- `seed` — minimal bootstrap; bash login, NOPASSWD wheel sudo, `inputs.self`
  baked at `/etc/seed-source`. Prompts t/y, runs `nixos-rebuild switch --flake
  /etc/seed-source#<choice>` (switch, not boot — activation must rewrite
  `/etc/wsl.conf` *now* so the next launch finds the new default user), marks
  `/var/lib/seed-bootstrap.done`, then `wsl.exe --terminate $WSL_DISTRO_NAME`.
- `thixos` — interactive dev. User `thom` has passwordless sudo and Nix daemon
  trust through NixOS-WSL. SSH accepts keys only. The full toolchain and
  Tailscale run here.
- `yoloixos` — restricted agent profile. The agent has no wheel membership,
  sudo or Nix daemon trust. SSH, Windows interop and automount are disabled.
  Use a newly built seed for these settings. Earlier images inherited
  passwordless sudo and Windows interop from NixOS-WSL.

WSL shares networking across distributions. Use a separate VM for untrusted
code. The agent's `user-1000.slice` limits memory to 4 GB and CPU to two cores.
Its IP filters block local and private addresses for processes in that slice,
with an exception for WSL's default DNS tunnel at `10.255.255.254`. Check
`cat /proc/self/cgroup` and `systemctl show user-1000.slice -p IPAddressDeny`
in the guest. WSL processes outside the slice bypass these limits.

On first login, select just the requested repository when creating the token.
GitHub CLI stores the login and supplies credentials to Git on demand.

## Update

Inside thixos:
```shell
sudo nixos-rebuild switch --flake ~/src/github.com/tteggel/.dotfiles#thixos
```
(Inside yoloixos this is intentionally impossible.)

The palette's **Update system** command refreshes `flake.lock` (including the
Rex snapshot input) and `home/entire-plugins.json`, rebuilds, then commits and
pushes those pins. It follows the configured branches and tags; it does not
choose newer release tags.

Manual upgrades also cover merman's release tag in `flake.nix`, Linear's version
and archive hash in `home/home.nix`, and the actions in
`.github/workflows/build.yml`. Keep Playwright's tag matched to the BookCreator
test lockfile. The shared toolchain uses Node 24. For repositories with a
different Playwright version, use the browsers from that project's dev shell.
Linear 4 uses `linear issue git start` for the former `linear issue start` flow.

thixos deletes system generations older than 30 days and collects unused Nix
store paths weekly (`nix.gc` in `nixos/configuration.nix`), or at the next start
if WSL was down. The current generation always stays; roll back only to one from
the last 30 days. To run it now: `sudo systemctl start nix-gc`.

Home Manager uses nix-direnv 4 or later. On a cache hit it leaves the file
watched by other shells alone. When it refreshes the BIOS shell it archives
the flake and lock file for the input roots. To refresh a cache created by
3.2.0, run `direnv reload` in that checkout after the rebuild.

The personal profile runs `podman image prune --force` weekly in the rootless
store. This clears dangling images, including unused build cache. It keeps
tagged images, containers and volumes. Check the schedule with
`systemctl --user list-timers podman-image-prune.timer`.

## Agent skills and Entire

`home/skills.nix` installs shared skills in `~/.agents/skills` and both Claude
profiles. The personal profile adds document tools and the Chrome DevTools
server. Keep legacy credentials and synced skills outside `~/.claude` because
Cursor reads that directory in work repositories.

Entire records Claude Code and Codex sessions here using Git refs. Check
`entire status --json` and review new Codex hooks with `/hooks`. The Git push
hook can publish checkpoints to this public repository. The project drops
images from new checkpoints. Entire stores its login in
`~/.config/entire/tokens.json` with mode `0600`.

For repositories already using Brain, the [0.7 migration](https://github.com/entireio/entire-brain/releases/tag/v0.7.0)
requires running `entire brain setup` in each after upgrading. This refreshes
agent instructions and push hooks.

## Agent permissions and Google Cloud PAM

`nixos/agent-permissions.nix` installs root-owned, read-only system policies for
Codex and Claude Code. These forbid `gcloud pam`, `gcloud alpha pam` and
`gcloud beta pam`. Repository settings and allow rules cannot override the
denies. Claude's bypass-permissions mode is disabled so it cannot skip the policy;
auto mode remains available.

Cursor's CLI has no managed policy file on Linux. Home Manager merges the same
three denies into `~/.cursor/cli-config.json` on every activation. For Cursor,
those denies and the SDK below are the only enforcement.

Home Manager also installs Codex forbidden rules and adds explicit denies to the
Claude launcher, including the standalone profiles. The root-owned managed
policies are installed by NixOS, not standalone Home Manager.

`home/google-cloud-sdk.nix` removes all three PAM command groups from the installed
SDK, including calls with global flags before `pam`. The same package supplies
the GCP helper scripts and keeps the GKE auth plugin. This applies to that SDK;
separately installed SDKs and direct PAM API requests require Google Cloud IAM
restrictions to block them.

Apply with the NixOS rebuild command above, then restart agent sessions. Check the
policy and SDK offline with `nix build .#checks.x86_64-linux.agent-permissions`.

## Rex on Windows with WSL tools

`home/rex.nix` installs the flake-pinned Linux Rex binary and its official
`rex.service` user unit. It starts at login, listens on the usual personal Unix
socket and `http://127.0.0.1:7297`, and restarts after a crash. Lingering keeps it
running between logins (already enabled for `thom` on thixos). Inspect it with:

```shell
systemctl --user status rex.service
journalctl --user -u rex.service
```

Home Manager pre-adds `thixos` at `http://127.0.0.1:7297` to the Windows Rex
app's remote hosts. An existing saved entry with the same host ID takes
precedence and keeps its display name. Consomme shares IPv4 localhost with
Windows. Keep the unauthenticated listener on `127.0.0.1`.

### Remote access over Tailscale

Phones and other machines reach Rex through its built-in Tailscale node, not the
system's tailscaled. Each server joins the tailnet as its own device,
`rex-<machine>`, at `https://rex-<machine>.<tailnet>.ts.net`. The machine name is
the NixOS `networking.hostName`, or `/etc/hostname` for the standalone profile.
A host can set `services.rex.tailscale.hostname` itself. Two machines with the
same name, such as thixos imported on two PCs, ask for the same device name, and
Tailscale numbers the second (`rex-thixos-1`).

Only the Tailscale account that enrolled a node may connect, so sign every server
and every device in with the same account. The tailnet needs MagicDNS and HTTPS
certificates turned on (admin console, DNS page).

- **A new server** signs in once: open the link that `rex server status` shows
  under `tailscale`. Rex keeps the identity in its state directory, under the
  node's name, so renaming it means signing in again. A switch doesn't restart
  Rex, so on a server that was already running, turn the node on until the next
  restart picks up the flag:

  ```shell
  rex server tailscale on --hostname rex-$(hostname)
  ```

- **A phone or iPad**: install Tailscale and sign in with the same account,
  then install Rex. Run `rex server tailscale pair` on the server and scan the
  QR code in the app. Repeat the pairing for each server.
- **Another computer**: install Tailscale with the same account, then add
  each server, for example `rex hosts add thixos https://rex-thixos.<tailnet>.ts.net`,
  or add the same address to the Rex app's remote hosts.

### Updating and restarting

**Update system** updates the Rex flake pin with the other inputs; **Rebuild
system** applies the current pins. Both are in the native Rex palette and open a
WSL terminal tab in the same Windows application window, with sudo input and
build output. Press Enter after completion to close that tab.

Every switch, including a direct `nixos-rebuild switch` or `home-manager switch`,
installs both configs, reloads the running WSL Rex server, and invokes **Reload
Config** on each connected Windows Rex app. Closed Rex instances stay closed;
reload failures print warnings without failing the switch.

A switch never restarts Rex itself. After a successful Rebuild, or an Update once
its commit and push have finished, `scripts/restart-rex.sh` restarts Rex only if
the running server is not the installed one: a different version (compare
`rex version` with `rex server status`), or a server running outside
`rex.service`. The latter is the one-time handover from the old manually started
server, which switches leave alone while removing the experimental
`nix profile add` installation. The restart runs as a detached systemd job three
seconds later, because it ends every program in Rex's terminals, including the
one that asked for it. The sessions come back, and so do Claude, Codex, lazygit
and the summary strips (see [After a server restart](#after-a-server-restart));
anything else is a shell in its directory. See
[Rex's upgrade guide](https://www.superlogical.com/rex/docs/linux/upgrading).

### Configuration

Apply this configuration through `nixos-rebuild switch` to install the Rex
service and workspace helpers. Home Manager installs
`config/rex/init.lua` on the WSL server. The Windows preview currently reads its
palette and shortcuts from its local Windows server, even when viewing a WSL
session, so Home Manager also installs a Windows loader at `%AppData%\rex\init.lua`
that registers the same shortcuts and forwards the custom actions to WSL.
The Windows app's settings come from `config/rex/windows-config.ini`, installed
as `%LocalAppData%\Superlogical\Rex\config.ini`; every switch overwrites changes
made in the app's Settings screen, so copy any you want to keep into the repo.
They turn on automatic installs on the snapshot channel, the one the flake pins
for WSL. The Windows app updates itself and the WSL server moves only with
**Update system**, so their versions can still differ.
`rex config check` validates the WSL config. Every rebuild or update reloads
both servers and the Windows app's shortcuts. For edits outside a rebuild, run
`bash scripts/reload-rex.sh` after installing the configs. The Windows server
must reload before the app; **Reload Config** alone can keep old shortcuts.

Shell logins open zsh; agents run their commands in bash. The coding
workspace, project picker and palette are on Rex's keys (below). The sandbox
profile has plain shells and agent tools.

This Windows preview was verified with **Client: Remote Control** enabled.
Disabling it caused the forwarded workspace shortcuts to stop responding in
testing; re-enabling it and running **Reload Config** restored them. Keep it
enabled for this experimental setup.

Pane navigation, resizing, moving, tool expansion, closing, and the project
picker use Rex's key-forwarding path to run workspace actions on the session's
server. This bypasses a Windows preview failure where custom action shortcuts
stop dispatching even though the same actions still work in the palette.

### Workspace

**Ctrl+Shift+/** lists every binding. It is generated from the `bindings` table
in `config/rex/init.lua`, the one place to change a key. Workspace keys use
Ctrl+Shift bindings; ordinary Ctrl+D/G/K/N/P/F/[ / ] remain
available to terminal applications. Locked mode (Ctrl+Shift+G) passes workspace
and Windows Rex shortcuts to the terminal, and Escape does not unlock it. Copy
and paste retain Rex's native Windows behavior outside lock.

- The **coding workspace** (Ctrl+Alt+Shift+T) opens in the
  focused pane's directory: Claude above Codex on the left, and Git, Files
  and a terminal on the right. Work directories use Cursor instead of Codex,
  using the model in `config/rex/init.lua` and the work login. Git starts
  expanded; the other tools collapse to one-line summary strips. Files uses
  Rex's built-in file browser, which also opens in its own tab from the
  **Files (Rex)** palette command. Ctrl+Alt+Shift+2 expands it. A strip names
  its tool's program by what reports it rather than by knowing each program:
  in zsh, `config/rex/command-status.zsh` reports each command's leading words
  (up to the first flag, leaving out assignments, URLs and addresses) as OSC
  7501 program status, and the strip times it; when the command fails, or
  succeeds after ten seconds or more, the report says so. Other programs are
  named from Rex's process details, such as an interpreter's script. Programs'
  own reports show too: OSC 7501 status (Claude Code working or waiting for
  permission), OSC 9;4 progress, desktop notifications and bells, listening
  ports, and a title that says more than the program and directory. Alerts
  that arrived while nobody could see the tool (a notification, a bell, or a
  status that waits, fails or ends work) colour the name's block until the
  tool is next seen with the app attached. Each strip also shows the
  directory, shortened as the Starship prompt shortens it (its `[directory]`
  settings, then fewer directories in a narrow strip), and Git: branch,
  upstream distance, changes by kind, stashes and any rebase or merge; a file
  manager's strip counts the directory's entries and its disk usage, measured
  in a thread for at most half a second. The strip is a status line in the
  prompt's powerline blocks, in their order and in the colours
  `starship.toml` gives its modules and palette: the blocks start at the
  left edge, and the prompt's darkest block colour (its time's) fills the
  rest of the width and is the strip's terminal background. It does not run
  Starship, whose own Git read strips could not share. A strip redraws when its tool's
  directory, program or reports change. While it is in the active tab and the
  Rex app is attached, it re-reads Git status and the directory every five
  seconds, and strips showing one repository share each Git read
  (`$XDG_RUNTIME_DIR/rex-summary/`). Each strip keeps one `rex do` connection
  for events and queries, so focus keys and background tabs start no
  processes. The original panes keep running off-layout. Rex sizes
  panes as shares of the window, so a row's share depends on the screen:
  the first strip in a window works out the window's height in pixels from
  the tallest pane's rows and cell height, and when the strips have been too
  short for a row, or a quarter too tall, for half a second, as after moving
  the window to a laptop's screen, it asks `workspace_fit` to make every
  strip there 1.6 rows tall: its row, centred in the 4 px pane padding
  (`pane_padding_y`, set in `config/rex/windows-config.ini` and by the
  workspace appearance action), and a little to spare. The largest open tool in
  each accordion makes up the difference, and new workspaces in the session
  start at that height.
- Focusing or expanding a collapsed tool takes space from the largest tool,
  keeping tools that have been grown into splits. Clicking a summary strip
  expands its tool the same way. Moving focus into the tools
  from the left returns to the tool last left while it is still open, otherwise
  the expanded one, rather than Rex's nearest strip. Growing a strip turns it into
  a normal split, and shrinking it back restores its summary. A tool open alone
  already has its accordion's height, so it resizes the whole accordion like a
  pane: against the next pane in its column (whose largest member gives way, if
  that is an accordion too), or by widening or narrowing a column it fills.
  Closing an open tool gives its space to one other: the tool still open, or
  else the one above it. A new pane (Ctrl+Shift+N) opened from a tool joins the
  tools as a terminal below it, numbered from zsh 2, and takes the largest
  tool's space; closing it hands the space back. Elsewhere Ctrl+Shift+N splits
  the focused pane as Rex does.
- Accordions are edited like paredit lists. Slurp (Ctrl+Alt+Shift+0, 9, comma,
  period) pulls the pane below, above, left or right of the accordion in as a
  strip; barf (Ctrl+Alt+Shift+] and [) pushes the bottom or top member out
  through that edge, where it stays as an ordinary pane. Barf and slurp from
  the same side undo each other. Eject (Ctrl+Alt+Shift+P) sends the focused
  member out through the bottom. Wrap (Ctrl+Alt+Shift+W) makes the focused pane
  an accordion of its own, and splice (Ctrl+Alt+Shift+S) dissolves one back
  into ordinary panes. Split (Ctrl+Alt+Shift+X) cuts an accordion in two above
  the focused member, and join (Ctrl+Alt+Shift+M) merges it with the accordion
  next to it, undoing a split. `config/rex/init.lua` reads Rex's two-way
  splits as rows and columns; only each member's accordion ID is saved, so
  two accordions can share a column. The
  palette's **Describe workspace layout** writes the result in the tests'
  notation, such as `(row (col Claude Codex) (acc Git* Files zsh))`, where
  `*` marks an open member. Opposite resize
  and swap steps retrace exact previous layouts, even across reloads and
  reconnects; any other layout change starts a new sequence. Closing a summary
  also closes its hidden pane; closing a Rex tab closes its hidden tools. A
  summary that crashes starts again while its tool keeps running.
- The **project picker** (Ctrl+Shift+O) lists recent
  projects first, with history kept across server restarts. It returns to an
  existing coding tab or opens the project in a new one, titled `org/repo` from
  the Git origin. It also clones GitHub repos into `~/src/github.com/org/repo`.
- Run **Apply workspace appearance** once from the native palette for compact
  panes, hidden title/header bars and pane controls, inactive-pane dimming, an
  accent edge on the active pane, copy on selection, and ZedMono NF. Rex's
  dimming fades text only; no setting darkens an inactive pane's background.
  Appearance settings belong to the Windows
  client; use the palette's **Pane Headers** and **Show Window Controls**
  settings to show them again. Keep **Autobalance Splits** off (the appearance
  action disables it): summary swaps add and remove panes, so auto-balancing
  can overwrite accordion heights during fast navigation.

New coding tabs start agents fresh; returning to an existing project keeps its
programs running. Each Rex session keeps its workspace state in
`$XDG_STATE_HOME/rex/workspace/<session>.json`, written only when an action
changes it. A save forgets the session's closed windows, and a session's first
save deletes the files of sessions that have ended.

### After a server restart

Rex restores every session with the same IDs: its tabs, panes and hidden tools,
so the workspace state above carries over. Files is Rex's own browser and
reopens its folder. Each terminal starts again as a shell in its directory, with
its program only if a resume rule trusts it. The rules are in
`config/rex/init.lua`, and `rex config check` lists those in force.

- **Claude Code** comes back as `claude --resume <id>`, with the flags it was
  started with. It runs through the `claude` wrapper (`home/claude.nix`) again,
  so an update applies. Rex's SessionStart hook, which both profiles get from
  `config/claude/settings.json`, reports each session to its terminal. A
  session started before the hook was installed, or in a folder Claude doesn't
  trust yet, isn't reported.
- **Codex** reports nothing, so Rex detects it and runs `codex resume --last`,
  the newest session in its directory. Two Codex panes in one directory both
  resume that one, and a Codex pane that was never used resumes the one before.
  The `codex` wrapper (`home/codex.nix`) stays in front of Codex so that Rex
  can read what it runs.
- **lazygit** and the **summary strips** are detected and started again. Each
  strip runs `rex-summary` as its own program for this.
- Cursor, editors and anything else started in a shell come back as that shell.

A resumed program runs as a job of that shell, so quitting it leaves a shell in
the pane instead of closing it. Rex keeps the commands it will resume in its
state directory, in plain text.

### Tests

`nix build .#checks.x86_64-linux.rex-scripts` runs the update/restart,
project-picker and summary-strip suites (`tests/rex-maintenance.py`,
`tests/rex-picker.py`, `tests/rex-summary.py`) in the build sandbox, with
isolated host commands and local Git repositories. The summary suite covers
naming, Git parsing, reports, layout, directory measures and the zsh hook. The
check also loads `config/rex/init.lua` with the installed Rex and fails if a
resume rule is missing or left out.
`python3 tests/rex-workspace.py` checks layouts, summaries, navigation, help, and
closing against the running WSL Rex server. It uses disposable sessions and
preserves the existing workspace. The Git-refresh checks expect the Windows Rex
app to be connected; without it, strips skip periodic Git reads.

## WSL networking and authentication

`config/wslconfig` selects Consomme. Activation copies it to the current
Windows user's `.wslconfig`, which applies to all their distros. Mirrored mode previously dropped the guest's
default route on Wi-Fi NIC events, so switching back can reintroduce that problem.

Firebase's browser login normally opens a dual-stack `[::]` callback listener.
Consomme currently refuses IPv4 connections to that listener and hangs forwarding
IPv6 from Windows ([WSL#41860](https://github.com/microsoft/WSL/issues/41860)).
`home/home.nix` patches Firebase to listen on `127.0.0.1` instead; both
`firebase login --reauth` and `gcloud-reauth` use that package. Firebase also
picks its port by binding and instantly closing it on every local address.
Consomme keeps a phantom listener for each probe for about a minute, and a real
bind that follows on the same port is silently moved to a random port when one
side is a wildcard and the other a specific address of the same family (0.0.0.0
against 127.0.0.1, `::` against `::1`). The login redirect to `localhost:9005`
then finds nothing and the CLI waits forever, so the patch probes only
`127.0.0.1`. The substitutions fail the build if upstream changes either spot,
so the workaround gets reviewed on upgrades. Before rebuilding,
`firebase login --reauth --no-localhost` bypasses the callback entirely using
Firebase's supported code-paste flow. Agent shells get that flow regardless:
Firebase treats `CLAUDECODE` and similar variables as non-interactive. Run the
login from a normal pane, or add `--interactive`.

gcloud's browser logins listen on `127.0.0.1:8085` and redirect to
`localhost:8085`. Since SDK 591, the vendored google-auth-oauthlib also reserves
`::1:8085` with `bind()` and no `listen()`, so a browser that tries `::1` first
is refused and falls back to `127.0.0.1`. Consomme mirrors that bind as a Windows
`[::1]` listener that accepts and never forwards, so Windows Chrome hangs on
`::1` and the login waits forever. `home/google-cloud-sdk.nix` patches the
redirect host to `127.0.0.1`, which skips both the reservation and `::1`. Google
accepts it for both gcloud clients. The substitution fails the build if upstream
changes it. To spot this, run `netstat.exe -ano` from WSL and look for a
`dllhost` `[::1]:<port>` listener. `ss -ltn` won't show the guest socket, because
it lists only listening sockets. Don't connect to the callback port while a login
is waiting, because gcloud serves only one request. On an unpatched build,
change `localhost` to `127.0.0.1` in the hanging tab's URL.

Neither CLI opens its login page by itself in a Rex pane. On Linux, gcloud
launches a browser only when `DISPLAY`, `WAYLAND_DISPLAY` or `MIR_SOCKET` is set.
Otherwise it prints a link and asks for a pasted code. The Rex service sets none
of these, so `gcloud-reauth` sets `DISPLAY` to WSLg's `:0`. Firebase opens its
page through the `open` package, which ignores `$BROWSER` and runs `cmd.exe`,
which is not on PATH. `home/home.nix` therefore patches Firebase to use
`$BROWSER` when it is set. `gcloud-reauth` sets `BROWSER=open-browser` and
`CHROME_PROFILE=bookcreator.dev`, so all three logins open in that Windows Chrome
profile, regardless of which profile had focus last. `open-browser` looks up the
profile's directory by name in Chrome's `Local State`. If no profile has that
name, it opens the page without choosing a profile.

Node dev servers hit the same wall. `listen(port)` with no host binds `[::]`, so
Windows Chrome gets `ERR_CONNECTION_REFUSED` from, for example,
`https://app-local.dev.bookcreator.com:3000`. `config/node/ipv4-listen.js` is
preloaded into every Node process started from a login shell (`NODE_OPTIONS`, a
session variable in `home/shell.nix`) and makes a host-less `listen` bind
`0.0.0.0` instead. Servers that pass a host are untouched and
`NODE_LISTEN_DUALSTACK=1` switches the shim off. It does not cover servers that
are not Node, or Node started outside a login shell or with its own
`NODE_OPTIONS`. The `*-local.dev.bookcreator.com` names point at localhost
through `networking.hosts` on thixos and, for Windows, through the
`--host-resolver-rules` flag on the Chrome (DevTools MCP) shortcut. If a server
reports one port and `ss -ltn` shows another, a probe on a different address
poisoned it; wait a minute or probe and bind the same address.

For a complete outage, collect evidence **before** restarting anything. Home
Manager installs a Windows-side tool that remains available when WSL is broken.
Run from Windows PowerShell after rebuilding. Windows blocks scripts by default,
so bypass the execution policy for this one process:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\wsl-network\wsl-network.ps1"
```

Reports go to `%LOCALAPPDATA%\wsl-network\reports`. They compare Windows and
guest HTTPS requests by hostname and IP, and record routes, DNS ownership,
firewall policy, host services and recent Windows networking errors. Individual
WSL commands time out so a stuck guest does not block the rest of the report.
Use `-Distro <name>` if the distro was imported under another name.

If only hostname requests fail, inspect DNS: WSL and Tailscale have both been
observed rewriting `/etc/resolv.conf`. If guest requests to IPs fail while the
Windows probes work, the WSL backend or filtering path is implicated. If both
fail, investigate the Windows connection; Windows logged Wi-Fi limited-connectivity
recovery and DNS timeouts during the October 2026 investigation. A healthy
snapshot had outbound/loopback allowed and no explicit Windows block rules;
this does not establish what happened during an earlier outage.

To try recovery without rebooting Windows, save work in **all** WSL distros,
then run from **elevated Windows PowerShell**:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\wsl-network\wsl-network.ps1" -Recover
```

This captures a report, runs `wsl --shutdown`, then restarts the Windows
`WslService` (or legacy `LxssManager`). Terminating/rebooting one guest leaves
host services running. Reopen WSL and run the report again to check recovery.
The service restart is a recovery attempt; the intermittent outage's cause
has not yet been reproduced. Firewall policy is unchanged.

## Embedded debug probes (USB/IP passthrough)

`thixos` forwards a USB debug probe from Windows into WSL over USB/IP, so you can
flash/debug ARM/RISC-V targets (e.g. a Pico running `debugprobe` firmware wired to
a target Pico 2 / RP2350 over SWD). `nixos/embedded.nix` provides **only the USB
plumbing**: the `wsl.usbip` client, the `vhci_hcd` kernel module, an auto-attach
service, and a udev rule giving `thom` (via `plugdev`) non-root access to the probe.
**The toolchain (probe-rs etc.) lives in your project's devshell, not the system.**

### One-time setup

On Windows (admin PowerShell) — install the USB/IP daemon and share the probe:
```powershell
winget install usbipd
usbipd list                  # note the BUSID of your probe, e.g. 3-1
usbipd bind --busid <BUSID>  # plain bind — NOT --force (see Troubleshooting)
```
Set `autoAttach = [ "<BUSID>" ];` in `nixos/embedded.nix`, rebuild, then restart
WSL once (the restart loads `vhci_hcd` and applies the `plugdev` group):
```shell
sudo nixos-rebuild switch --flake ~/src/github.com/tteggel/.dotfiles#thixos
```
```powershell
wsl --shutdown               # from Windows; reopen thixos afterwards
```

### Day-to-day (hands-off)

Nothing — a systemd service (`usbip-auto-attach@<BUSID>`) polls every second and
(re)attaches the probe across boots, replugs and resets. Confirm with `lsusb`
(probe shows up, e.g. `2e8a:000c`). Manual override: `usbip-attach [VID:PID]`.

### The toolchain (in your project, not the dotfiles)

probe-rs is intentionally not system-installed — add it to the project devshell:
```nix
devShells.default = pkgs.mkShell {
  packages = [ pkgs.probe-rs-tools /* + rust toolchain, flip-link, … */ ];
};
```
Then `probe-rs list` sees the probe (via the system udev rule) and you flash with
`probe-rs run --chip RP235x <elf>` (`probe-rs chip list | grep -i rp235` for the
exact chip name).

### Troubleshooting (lessons learned)

- **Never `usbipd bind --force`.** It permanently swaps the device onto usbipd's
  VBoxUSB stub driver; it then flip-flops ("Shared (forced)" toggling) and the WSL
  attach alternates *"Device in error state"/"not found"*. Use plain `bind`. To
  recover a stuck device: Device Manager → Uninstall device → unplug/replug, then
  plain `bind`. If plain `bind` won't hold, a USB filter driver (real VirtualBox, or
  RDP/AV USB redirection) is claiming it — remove that.
- **Not in `lsusb`, `usbip port` says "is vhci_hcd loaded?"** → the module didn't
  load. It's `boot.kernelModules = [ "vhci_hcd" ]`; needs a `wsl --shutdown` (or
  `sudo modprobe vhci_hcd` to load immediately).
- **Can't reach the server** (`usbip list -r 127.0.0.1` fails) → Windows Firewall
  rule for TCP 3240. `snippetIpAddress = "127.0.0.1"` assumes WSL shares Windows'
  localhost — true for consomme (which `config/wslconfig` sets) and mirrored
  networking; NAT mode uses the eth0 gateway instead.
- No custom kernel is built — USB/IP rides the stock WSL2 kernel. *"WSL kernel is
  not USBIP capable"* → `wsl --update`.
- **Same port**: `bind`/`autoAttach` key on the physical port (busid); a different
  port needs a one-time `bind` + `autoAttach` update.

## GUI apps (Obsidian) and the WSLg blank-window bug

`thixos` ships Obsidian. WSL 2.7.3+ stopped mounting `/mnt/shared_memory`, and
without it WSLg drops to a copy path that paints nothing — GUI apps get a
taskbar entry, a blank surface, and `[WARN:COPY MODE]` in the title
([microsoft/wslg#1456](https://github.com/microsoft/wslg/issues/1456)).
`nixos/wslg.nix` restores the mount as a tmpfs, early enough for the handshake
weston does once at WSLg startup. Takes effect after a `wsl --shutdown`.

Check it landed:
```shell
findmnt /mnt/shared_memory                                # tmpfs, mode 1777
grep rdp_allocate_shared_memory /mnt/wslg/weston.log      # no "Failed to open"
```

## Spawn a new WSL distro from inside thixos

Run `wsl-spawn`. It prompts for a name, downloads the latest `seed.wsl` from
GitHub Releases, verifies the build attestation, runs `wsl.exe --import`, and launches it — landing you back at
the t/y prompt inside the new distro. Use `wsl.exe -d <name>` to return to it.

## Install (Ubuntu / Non-NixOS Standalone)

Just the home-manager profile, no system-level isolation:
```shell
sh <(curl -L https://nixos.org/nix/install) --daemon
echo "trusted-users = root $USER" | sudo tee -a /etc/nix/nix.conf
sudo systemctl restart nix-daemon
mkdir -p ~/.config/nix && echo "experimental-features = nix-command flakes" >> ~/.config/nix/nix.conf
mkdir -p ~/src/github.com/tteggel
git clone https://github.com/tteggel/.dotfiles.git ~/src/github.com/tteggel/.dotfiles
MINIMAL_ENV=1 nix run home-manager/master -- switch --impure -b backup \
  --flake ~/src/github.com/tteggel/.dotfiles#thom@nix
# then, once the binary cache has primed, the full env:
home-manager switch --impure -b backup --flake ~/src/github.com/tteggel/.dotfiles#thom@nix
```
Swap `thom@nix` for `agent@nix` to take the restricted agent profile (no
infrastructure tools; relies on shell-level discipline, not kernel
isolation).
