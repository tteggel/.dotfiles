# .dotfiles

- `flake.nix` defines WSL hosts `thixos`, `yoloixos` and `seed`, plus standalone Home Manager profiles `thom@nix` and `agent@nix`. See `README.md` for deployment and WSL workarounds.
- Keep shared settings in `home/base.nix` and `home/agents.nix`. Personal Rex helpers belong in `home/rex.nix`, bindings and resume rules in `config/rex/init.lua`.
- `home/work.nix` routes work repositories to the work Claude login, Cursor and the work Git identity. Keep Playwright's browser tag aligned with BookCreator's `@playwright/test` lockfiles.
- **Update system** refreshes both pin files, rebuilds, commits and pushes. **Rebuild system** uses current pins. Either may restart Rex.

## Verify

- `nix build .#checks.x86_64-linux.{rex-scripts,agent-permissions}`
- `python3 tests/rex-workspace.py` uses disposable live sessions. Git refresh needs the Windows Rex app connected.
