#!/usr/bin/env bash
set -euo pipefail

[ -f /var/lib/seed-bootstrap.done ] && exit 0

clear
cat <<'EOF'

   ___  ___  ___  __
  / __|/ _ \/ _ \/ /
  \__ | __/  __/ /
  |___/\___|\___/_/


EOF
echo "Welcome to the .dotfiles seed."
echo
echo "  t) thixos   — interactive dev workstation (sudo, Tailscale, interop)"
echo "  y) yoloixos — restricted agent runtime (no sudo, no interop)"
echo

choice=""
while [ -z "$choice" ]; do
  printf "Choice [t/y]: "
  if ! read -r ans </dev/tty; then
    echo "No TTY; aborting." >&2
    exit 1
  fi
  case "${ans:-}" in
    t|T) choice=thixos ;;
    y|Y) choice=yoloixos ;;
    *)   echo "Pick t or y." ;;
  esac
done

if [ "$choice" = yoloixos ]; then
  echo
  echo "The agent user has no sudo. Use a separate VM for untrusted code."
  printf "Type YOLO to confirm: "
  read -r confirm </dev/tty || true
  if [ "${confirm:-}" != "YOLO" ]; then
    echo "Aborted."
    exit 1
  fi
fi

echo
echo "Activating $choice (closures from cache.numtide.com)..."
# `switch`, not `boot`: activation rewrites /etc/wsl.conf (and /etc/passwd) on
# disk now. With `boot`, those files stay on seed's config until the staged
# generation activates on next launch — but wsl.exe reads /etc/wsl.conf *before*
# /init runs activation, so it tries to spawn the relay as the now-vanished
# `seed` user and the first post-terminate boot fails.
# Keep the marker write in the same privileged process. yoloixos removes
# sudo during the switch, before the original seed shell returns.
sudo bash -e -c '
  nixos-rebuild switch --flake "/etc/seed-source#$1"
  install -m 0644 /dev/null /var/lib/seed-bootstrap.done
' seed-bootstrap "$choice"

echo
echo "Activated $choice. Terminating this WSL instance — relaunch to enter $choice."
sync
if ! /mnt/c/Windows/System32/wsl.exe --terminate "$WSL_DISTRO_NAME"; then
  echo "From Windows, run wsl --terminate $WSL_DISTRO_NAME before relaunching."
  exit 1
fi
