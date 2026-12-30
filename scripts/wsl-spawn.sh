#!/usr/bin/env bash
set -euo pipefail

wsl=/mnt/c/Windows/System32/wsl.exe
if [ ! -x "$wsl" ]; then
  echo "Windows interop required." >&2
  exit 1
fi

default_name="seed-$(date +%Y%m%d-%H%M%S)"
printf "New WSL distro name [%s]: " "$default_name"
read -r name </dev/tty || true
name=${name:-$default_name}

if [[ ! "$name" =~ ^[A-Za-z0-9._-]+$ || "$name" == -* || "$name" == *. ]]; then
  echo "Invalid name (use A-Za-z0-9._- and avoid leading dashes and trailing dots)." >&2
  exit 1
fi

distros=$(WSL_UTF8=1 "$wsl" -l -q | tr -d '\000\r')
if grep -Fxiq -- "$name" <<<"$distros"; then
  echo "WSL distro '$name' already exists." >&2
  exit 1
fi

if ! profile=$(windows-profile); then
  echo "Could not resolve Windows %USERPROFILE%." >&2
  exit 1
fi
install_root_win="$(/sbin/wslpath -w "$profile")\\WSL\\${name}"

tarball=$(mktemp --suffix=.wsl)
trap 'rm -f "$tarball"' EXIT

echo "Downloading latest seed.wsl from GitHub..."
curl --fail --location --output "$tarball" \
  "https://github.com/tteggel/.dotfiles/releases/latest/download/seed.wsl"

gh attestation verify "$tarball" --repo tteggel/.dotfiles \
  --signer-workflow tteggel/.dotfiles/.github/workflows/build.yml --source-ref refs/heads/master
tarball_win=$(/sbin/wslpath -w "$tarball")
echo "Importing as WSL distro: $name (install dir: $install_root_win)"
"$wsl" --import "$name" "$install_root_win" "$tarball_win"

echo "Launching $name — you'll be prompted to pick thixos or yoloixos."
exec "$wsl" -d "$name"
