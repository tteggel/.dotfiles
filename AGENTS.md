# .dotfiles

NixOS and Home Manager configuration for `thixos`, a WSL2 development machine,
and `yoloixos`, a restricted agent sandbox. Rex is the development workspace.

## Repository structure

- `flake.nix`, `flake.lock` — pinned inputs, NixOS configurations (`thixos`,
  `yoloixos`, `seed`), standalone Home Manager profiles (`thom@nix`, `agent@nix`),
  and checks.
- `nixos/` — OS configuration, WSL bootstrap, networking, isolation, and managed
  agent policies.
- `home/home.nix`, `home/agent.nix` — personal and sandbox user environments.
- `home/rex.nix` — Rex service, workspace helpers, Windows loader installation,
  and configuration reloads on activation.
- `config/rex/` — native workspace actions, bindings, Windows forwarding loader,
  and collapsed-tool summaries.
- `config/` — shell prompt, editor/tool settings, and Windows configuration.
- `scripts/` — shell applications packaged with `writeShellApplication`.
- `tests/` — Rex maintenance, picker, live workspace, and agent policy checks.
- `templates/` — development flake templates.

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
the Windows app. `config/rex/init.lua` owns workspace actions and keybindings;
its binding table also generates Ctrl+Shift+/ help.

- `session-picker` opens the Rex project picker. It offers recent projects,
  local directory search, GitHub/URL cloning, and Rex session switching.
  History lives in `$XDG_STATE_HOME/session-picker/recent` (default
  `~/.local/state/session-picker/recent`).
- `code-session` opens the Rex coding workspace. Work repositories use Cursor
  instead of Codex; agents start fresh, and existing project tabs keep running.
- `command-palette` opens Rex's native palette.
- `work-dir` (`home/work.nix`) identifies repositories under
  `~/src/github.com/bookcreator/` and `~/src/github.com/KamiHQ/`.
- `claude` (`home/claude.nix`) selects work or personal credentials by directory.
  It refuses a profile logged in with the other account; the work account is
  known only by its hash. `~/.claude` stays empty because Cursor reads it.
- `gcloud-switch`, `gcloud-reauth`, `gcloud-iap-ssh` provide GCP helpers.
- `wsl-spawn` imports and launches a fresh seed distro.
- `zed` and `open-browser` launch Windows applications from WSL.

Zsh uses Starship, Zoxide, fzf, and terminal titles showing `repo:branch`.
`EDITOR` / `VISUAL` use Helix; `MANPAGER` uses bat. `NODE_OPTIONS` preloads
`config/node/ipv4-listen.js` so host-less Node listeners bind IPv4; see the
README's WSL networking section. Agent wrappers load direnv without relying
on an interactive prompt hook.

`home/bookcreator.nix` supplies the shared BookCreator toolchain: Yarn Classic
(using the first `node` on PATH), pnpm, a JRE for Firebase emulators, node-gyp
build tools, psql, on-demand rootless Docker (`docker-daemon start`), ffmpeg,
lefthook, and Playwright browsers. Keep the `playwright-web-flake` input's tag
matched to the repositories' `@playwright/test` version. For Node 22 repositories,
use `nix shell nixpkgs#nodejs_22`.

## Verification

- `nix build .#checks.x86_64-linux.rex-scripts` runs isolated maintenance and
  project-picker tests.
- `python3 tests/rex-workspace.py` exercises the running Rex server using
  disposable sessions, preserving existing workspaces.
- `nix build .#checks.x86_64-linux.agent-permissions` checks managed agent
  policies and the Google Cloud SDK.

Home Manager symlinks tool configuration from `config/` into `~/.config/` and
copies Windows settings during activation. Keep workspace helpers in
`home/rex.nix`; the minimal and sandbox profiles use plain shells.
