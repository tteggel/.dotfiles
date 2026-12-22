#!/usr/bin/env bash
# Restart Rex only when a switch left it running something other than the
# installed server: an older version, or a server outside rex.service (the
# one-time handover from the experimental manually started server).
# Restarting ends every program in Rex's terminals, including the one running
# this, so the restart itself (--now) runs in a detached systemd job. Sessions
# come back, with the programs config/rex/init.lua's resume rules name.
set -euo pipefail

if [ "${1:-}" != "--now" ]; then
  status=$(rex --autostart=false server status 2>/dev/null) || exit 0
  command -v systemd-run >/dev/null 2>&1 || exit 0
  systemctl --user cat rex.service >/dev/null 2>&1 || exit 0
  running=$(sed -n 's/^version: //p' <<<"$status")
  installed=$(rex version | sed -n '1s/^rex //p')
  if [ "$running" != "$installed" ]; then
    reason="Rex $installed is installed; $running is running"
  elif ! systemctl --user is-active --quiet rex.service; then
    reason="Rex is running outside rex.service"
  else
    exit 0
  fi
  echo "==> $reason. Rex restarts in 3 seconds; Claude, Codex and lazygit come back; other terminal programs end."
  systemd-run --user --collect --unit="rex-restart-$BASHPID" \
    --on-active=3s --timer-property=RemainAfterElapse=no \
    -- "$(command -v bash)" "$0" --now
  exit 0
fi

# Never stop the legacy server before its replacement unit is installed.
systemctl --user cat rex.service >/dev/null
if ! systemctl --user is-active --quiet rex.service; then
  # One-time handover from the experimental manually started personal server.
  if rex --autostart=false server status >/dev/null 2>&1; then
    rex --autostart=false server stop
  fi
fi
systemctl --user restart rex.service
