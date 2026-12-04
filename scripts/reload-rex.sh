#!/usr/bin/env bash
# Home Manager runs this after installing both the WSL and Windows configs.
set -euo pipefail

# A system switch must not start Rex just to reload its configuration.
rex() { command rex --autostart=false "$@"; }
warn() { printf 'Warning: %s\n' "$*" >&2; }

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
