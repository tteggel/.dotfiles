#!/usr/bin/env bash
# Home Manager runs this after installing both the WSL and Windows configs.
set -euo pipefail

# A system switch must not start Rex just to reload its configuration.
rex() { command rex --autostart=false "$@"; }
warn() { printf 'Warning: %s\n' "$*" >&2; }

# The Windows app gets its shortcuts from its local server, even while viewing
# WSL. client.config.reload alone just reads that server's existing keymap.
# Explicit executable paths also support Windows installs outside the default.
windows_servers=("$@")
if [ "${#windows_servers[@]}" -eq 0 ]; then
  for bin_dir in /mnt/c/Users/*/AppData/Local/Superlogical/Rex/bin; do
    if [ -x "$bin_dir/rex.exe" ]; then
      windows_servers+=("$bin_dir/rex.exe")
    elif [ -x "$bin_dir/rex-server.exe" ]; then
      windows_servers+=("$bin_dir/rex-server.exe")
    fi
  done
fi
for windows_server in "${windows_servers[@]}"; do
  [ -x "$windows_server" ] || continue
  "$windows_server" --autostart=false server status >/dev/null 2>&1 || continue
  echo "==> Reloading Windows Rex server configuration"
  "$windows_server" --autostart=false config reload ||
    warn 'Windows Rex server configuration could not be reloaded.'
done

if ! rex server status >/dev/null 2>&1; then
  exit 0
fi

echo "==> Reloading WSL Rex configuration"
rex config reload || warn 'WSL Rex configuration could not be reloaded.'

clients=$(rex client list --json) || {
  warn 'Could not list Rex clients for Windows config reload.'
  exit 0
}
windows_clients=$(jq -r '
  (.clients // [])[]
  | select(.info.kind == "app" and .info.platform == "windows")
  | select(.connection_state != "lost")
  | .client_id
' <<<"$clients") || {
  warn 'Could not read the Windows Rex client list.'
  exit 0
}

while IFS= read -r client; do
  [ -n "$client" ] || continue
  details=$(rex client inspect "$client" --json) || {
    warn "Could not inspect Windows Rex client $client."
    continue
  }
  # The preview also creates an auxiliary connection with no client actions.
  jq -e 'any((.actions // [])[]; .name == "client.config.reload")' <<<"$details" >/dev/null || continue
  echo "==> Reloading Windows Rex configuration ($client)"
  rex --client "$client" 'do' client.config.reload ||
    warn "Windows Rex configuration could not be reloaded for $client."
done <<<"$windows_clients"
