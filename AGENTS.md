# .dotfiles

NixOS and Home Manager configuration for `thixos`, a WSL2 development machine,
and `yoloixos`, a restricted agent sandbox. Rex is the development workspace.

## Repository structure

- `flake.nix`, `flake.lock` — pinned inputs, NixOS configurations (`thixos`,
  `yoloixos`, `seed`), standalone Home Manager profiles (`thom@nix`, `agent@nix`),
  and checks.
- `nixos/` — OS configuration, WSL bootstrap, networking, isolation, and managed
  agent policies.
- `home/home.nix`, `home/agent.nix` — personal and sandbox user environments,
  both built on `home/base.nix` (shell, Git, Nix, CLI tools) and
  `home/agents.nix` (coding agents, skills, MCP and their settings).
- `home/rex.nix` — Rex service, workspace helpers, Windows loader and settings
  installation, and configuration reloads on activation.
- `config/rex/` — native workspace actions, bindings, Windows forwarding loader,
  Windows app settings, collapsed-tool summaries, and the zsh hook that
  reports each command's status to them.
- `config/` — shell prompt, editor/tool settings, and Windows configuration.
- `scripts/` — shell applications packaged with `writeShellApplication`.
- `tests/` — Rex maintenance, picker, live workspace, and agent policy checks.

## Deploying changes

```bash
# NixOS
sudo nixos-rebuild switch --flake ~/src/github.com/tteggel/.dotfiles#thixos

# Standalone / Ubuntu
home-manager switch --impure --flake ~/src/github.com/tteggel/.dotfiles#thom@nix
```

The palette's Update system command updates `flake.lock` and
`home/entire-plugins.json`, rebuilds, then commits and pushes those pins.
Rebuild system applies the existing pins. Both reload configurations during
activation and schedule a Rex restart afterward only when needed; see the README.

## Workspace and shell

Shell logins open normally. Rex runs as a personal user service, accessed from
the Windows app, and from phones and other machines through Rex's built-in
Tailscale node, `rex-<machine>`; see the README. `config/rex/init.lua` owns
workspace actions and keybindings; its binding table also generates
Ctrl+Shift+/ help. Its resume rules say which terminal programs come back after
a server restart (README: "After a server restart").

- `session-picker` is the Rex project picker behind Ctrl+Shift+O. It offers
  recent projects, local directory search, GitHub/URL cloning, and Rex session
  switching. History lives in `$XDG_STATE_HOME/session-picker/recent` (default
  `~/.local/state/session-picker/recent`).
- The coding workspace (Ctrl+Alt+Shift+T) uses Cursor instead of Codex in work
  repositories; agents start fresh, and existing project tabs keep running.
- `work-dir` (`home/work.nix`) identifies repositories under
  `~/src/github.com/bookcreator/` and `~/src/github.com/KamiHQ/`.
- `claude` (`home/claude.nix`) selects work or personal credentials by directory.
  It refuses a profile logged in with the other account; the work account is
  known only by its hash. `~/.claude` stays empty because Cursor reads it.
- `gcloud-switch`, `gcloud-reauth`, `gcloud-iap-ssh` provide GCP helpers.
  `gcloud-reauth` opens its logins in Windows Chrome's bookcreator.dev
  profile (`CHROME_PROFILE`, read by `open-browser`).
- `wsl-spawn` imports and launches a fresh seed distro.
- `zed` and `open-browser` launch Windows applications from WSL.

The login shell is zsh, with autosuggestions, syntax highlighting, Starship,
Zoxide and fzf (`home/shell.nix`). Agents get bash, the shell they write
commands for: every agent wrapper sets `SHELL` to bash, and bash keeps no
aliases or prompt. Environment variables are Home Manager session variables,
which both shells' login startup loads, including the login shells Rex starts
pane commands through; interactive settings go in zsh.
`EDITOR` / `VISUAL` use Helix; `MANPAGER` uses bat. `NODE_OPTIONS` preloads
`config/node/ipv4-listen.js` so host-less Node listeners bind IPv4; see the
README's WSL networking section. Agent wrappers load direnv without relying
on an interactive prompt hook (`home/agent-direnv.nix`), and cache each load
for 30 minutes in `$XDG_RUNTIME_DIR/agent-direnv` (`/tmp/agent-direnv-$UID`
inside Codex's sandbox). Changes to `.envrc` or watched files such as
`flake.lock`, `direnv allow`/`deny` and `direnv reload` still reload, so a
devshell's shellHook runs on a reload rather than before every agent command.

`home/bookcreator.nix` supplies the shared BookCreator toolchain: Yarn Classic
(using the first `node` on PATH), pnpm, a JRE for Firebase emulators, node-gyp
build tools, psql, on-demand rootless Docker (`docker-daemon start`), ffmpeg,
lefthook, and Playwright browsers. Keep the `playwright-web-flake` input's tag
matched to the repositories' `@playwright/test` version. For Node 22 repositories,
use `nix shell nixpkgs#nodejs_22`.

## Verification

- `nix build .#checks.x86_64-linux.rex-scripts` runs isolated maintenance,
  project-picker and summary-strip tests, and loads `config/rex/init.lua`
  to check its resume rules.
- `python3 tests/rex-workspace.py` exercises the running Rex server using
  disposable sessions, preserving existing workspaces. Its Git-refresh checks
  need the Windows Rex app connected.
- `nix build .#checks.x86_64-linux.agent-permissions` checks managed agent
  policies and the Google Cloud SDK.

Home Manager symlinks tool configuration from `config/` into `~/.config/` and
copies Windows settings during activation. Keep workspace helpers in
`home/rex.nix`; the minimal and sandbox profiles use plain shells.
