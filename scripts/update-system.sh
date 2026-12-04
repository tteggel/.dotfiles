#!/usr/bin/env bash

# Bump the flake inputs and Entire plugins, switch to the result, then commit.
#
# The Entire plugins are pinned in their own lockfile, home/entire-plugins.json
# (see home/entire-plugins.nix for why), which is bumped here too.

set -euo pipefail

DOTFILES="$HOME/src/github.com/tteggel/.dotfiles"
PLUGINS="home/entire-plugins.json"
LOCKS=("flake.lock" "$PLUGINS")

# Refuse to run over lock edits that aren't committed yet — this script ends in
# a commit of exactly these files, and would otherwise sweep them up.
for lock in "${LOCKS[@]}"; do
  if ! git -C "$DOTFILES" diff --quiet HEAD -- "$lock"; then
    echo "Error: $lock has uncommitted changes" >&2
    exit 1
  fi
done

echo "==> Updating flake.lock"
nix flake update --flake "$DOTFILES"

# Pin each plugin to its latest release, taking the hash from the release's
# checksums.txt, which is what `entire plugin install` verifies against.
# Plugins track stable releases (drafts and prereleases excluded) unless they
# set "channel": "nightly", which takes the newest release of any kind,
# nightly prereleases included.
echo "==> Updating $PLUGINS"
pins=$(<"$DOTFILES/$PLUGINS")
mapfile -t plugins < <(jq -r 'keys[]' <<<"$pins")
for name in "${plugins[@]}"; do
  repo="entireio/entire-$name"
  channel=$(jq -r --arg name "$name" '.[$name].channel // "stable"' <<<"$pins")
  case $channel in
    stable)
      tag=$(gh api "repos/$repo/releases/latest" --jq .tag_name) ;;
    nightly)
      tag=$(gh api "repos/$repo/releases" \
        --jq 'map(select(.draft | not)) | max_by(.published_at) | .tag_name') ;;
    *)
      echo "Error: $name has unknown channel '$channel'" >&2
      exit 1 ;;
  esac
  version=${tag#v}
  asset="entire-${name}_${version}_linux_amd64.tar.gz"
  sum=$(gh release download "$tag" -R "$repo" -p checksums.txt -O - |
    awk -v asset="$asset" '$2 == asset { print $1 }')
  if [[ -z $sum ]]; then
    echo "Error: $repo $tag has no checksum for $asset" >&2
    exit 1
  fi
  hash=$(nix hash convert --hash-algo sha256 --to sri "$sum")
  pins=$(jq --arg name "$name" --arg version "$version" --arg hash "$hash" \
    '.[$name] += {version: $version, hash: $hash}' <<<"$pins")
done
printf '%s\n' "$pins" >"$DOTFILES/$PLUGINS"

echo "==> Switching"
bash "$DOTFILES/scripts/rebuild-system.sh" --defer-rex-restart

git -C "$DOTFILES" add -- "${LOCKS[@]}"
if git -C "$DOTFILES" diff --cached --quiet -- "${LOCKS[@]}"; then
  echo "==> Inputs already current, nothing to commit"
else
  git -C "$DOTFILES" commit -m 'Update flake inputs'
  git -C "$DOTFILES" push
fi

# A restart ends this terminal, so it waits until the push has finished.
bash "$DOTFILES/scripts/restart-rex.sh"
