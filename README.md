# .dotfiles

A single minimal `seed.wsl` is published from every push to `master`. Importing it
gives you a tiny NixOS-WSL bootstrap that, on first interactive login, asks
which identity to take and `nixos-rebuild boot`s into it.

## Install (NixOS-WSL)

From Windows PowerShell:
```powershell
$tarball = "$env:USERPROFILE\Downloads\seed.wsl"
Invoke-WebRequest -Uri "https://github.com/tteggel/.dotfiles/releases/latest/download/seed.wsl" -OutFile $tarball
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

- `code-session` and `session-picker` open them with `code-work.kdl`. That layout
  has Cursor's CLI in place of Codex, on the work Cursor login.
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
repository, and run `cursor-agent login`. Claude and Cursor read the repositories'
`AGENTS.md` without help, and Cursor also reads `.cursor/rules`. Neither reads
`.github/copilot-instructions.md` or the skills in `.github/skills`.

## Architecture

- `seed` — minimal bootstrap; bash login, NOPASSWD wheel sudo, `inputs.self`
  baked at `/etc/seed-source`. Prompts t/y, runs `nixos-rebuild switch --flake
  /etc/seed-source#<choice>` (switch, not boot — activation must rewrite
  `/etc/wsl.conf` *now* so the next launch finds the new default user), marks
  `/var/lib/seed-bootstrap.done`, then `wsl.exe --terminate $WSL_DISTRO_NAME`.
- `thixos` — interactive dev. User `thom` (wheel), Tailscale, full toolchain.
- `yoloixos` — agent sandbox. User `agent` (no wheel), no interop, no
  automount, outbound firewall, 4GB / 200% CPU slice. **One-way: `agent` has
  no sudo, so the image can never be rebuilt.**

## Update

Inside thixos:
```shell
sudo nixos-rebuild switch --flake ~/src/github.com/tteggel/.dotfiles#thixos
```
(Inside yoloixos this is intentionally impossible.)

The palette's **Update system** command refreshes both flake lockfiles and
`home/entire-plugins.json`, rebuilds, then commits and pushes those pins. It
follows the configured branches and tags; it does not choose newer release tags
or rebase the Zellij shader fork onto upstream.

Manual upgrades also cover merman's release tag in `flake.nix`, Linear's version
and archive hash in `home/home.nix`, the Node major in `templates/nodejs/flake.nix`,
and the actions in `.github/workflows/build.yml`. For Zellij, follow the
local-build and lockfile steps in
[the shader guide](bespoke/zellij/dim-unfocused/AGENTS.md). Keep
Playwright's tag matched to the BookCreator test lockfile, and retain the OpenAI
document-skills revision while newer revisions omit the installed skills.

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

## WSL networking and authentication

`config/wslconfig` selects Consomme. Mirrored mode previously dropped the guest's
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

Node dev servers hit the same wall. `listen(port)` with no host binds `[::]`, so
Windows Chrome gets `ERR_CONNECTION_REFUSED` from, for example,
`https://app-local.dev.bookcreator.com:3000`. `config/node/ipv4-listen.js` is
preloaded into every Node process started from zsh (`NODE_OPTIONS`, set in
`home/shell.nix`) and makes a host-less `listen` bind `0.0.0.0` instead. Servers
that pass a host are untouched and `NODE_LISTEN_DUALSTACK=1` switches the shim
off. It does not cover servers that are not Node, or Node started outside zsh or
with its own `NODE_OPTIONS`. The `*-local.dev.bookcreator.com` names point at
localhost through `networking.hosts` on thixos and, for Windows, through the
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

Open the session-picker and press **Ctrl+Y** ("Create from seed"). It prompts
for a name, downloads the latest `seed.wsl` from GitHub Releases, runs
`wsl.exe --import`, and launches it — landing you back at the t/y prompt
inside the new distro. Locally-installed distros also show up in the
session-picker (`wsl/<name>`) for quick attach.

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
