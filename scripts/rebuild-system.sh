#!/usr/bin/env bash
# Switch to the current pins, then restart Rex if that changed its server.
# Pass --defer-rex-restart when the caller has more to do first.
set -euo pipefail

DOTFILES="$HOME/src/github.com/tteggel/.dotfiles"
if command -v nixos-rebuild >/dev/null 2>&1; then
  sudo nixos-rebuild switch --flake "$DOTFILES#thixos"
else
  home-manager switch --impure --flake "$DOTFILES#thom@nix"
fi
if [ "${1:-}" != "--defer-rex-restart" ]; then
  bash "$DOTFILES/scripts/restart-rex.sh"
fi
