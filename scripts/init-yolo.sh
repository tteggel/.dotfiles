#!/usr/bin/env bash
# The shell runs this until ~/.init-yolo-completed exists (home/agent.nix).
ppid=$(ps -p $$ -o ppid= | tr -d "[:space:]")
pppid=$(ps -p "$ppid" -o ppid= | tr -d "[:space:]")
pppbin=$(ps -p "$pppid" -o cmd= | tr -d "[:space:]")
if [ "$pppbin" = '/bin/login-f' ]; then
  exit 1
fi

clear
echo -e "\033[1;31m"
echo "             _       _               "
echo " _   _  ___ | | ___ (_)_  _____  ___ "
echo "| | | |/ _ \\| |/ _ \\| \\ \\/ / _ \\/ __|"
echo "| |_| | (_) | | (_) | |>  < (_) \\__ \\"
echo " \__, |\___/|_|\___/|_/_/\\_\___/|___/"
echo " |___/                               "
echo -e "\033[0m"
echo "=================================================="
echo "    Welcome to YOLO Mode (yoloixos Sandbox)"
echo "=================================================="
echo ""
echo "Use a fine-grained GitHub token for a single repository."
echo "WSL shares networking with other distributions."
echo ""
printf "Repository to clone (e.g. owner/repo): "
read -r repo < /dev/tty

if [ -z "$repo" ]; then
  echo "Repository is required. Aborting."
  sleep 2
  exit 1
fi

echo ""
# Generate the pre-filled PAT creation link
gh-sandbox-token "$repo" || exit 1
echo ""

printf "GitHub PAT: "
read -rs token < /dev/tty
echo ""

if [ -z "$token" ]; then
  echo "Token is required. Aborting."
  sleep 2
  exit 1
fi

umask 077
printf '%s\n' "$token" | gh auth login --hostname github.com --git-protocol https --with-token || {
  echo "Auth failed."
  sleep 2
  exit 1
}

unset token
# Let gh supply credentials on demand, without exporting the token to every
# shell, build and agent process.
gh auth setup-git --hostname github.com || exit 1

name=$(basename "$repo")
target="$HOME/src/$name"

mkdir -p "$HOME/src"
if gh repo clone "$repo" "$target"; then
  mkdir -p "$HOME/.init-yolo-completed"
  echo ""
  echo "=================================================="
  echo "  Setup Complete! Your agent is ready."
  echo "=================================================="
  sleep 2
else
  echo "Failed to clone repository."
  sleep 2
  exit 1
fi
