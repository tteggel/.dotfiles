CHROME="/mnt/c/Program Files/Google/Chrome/Application/chrome.exe"
if [ -x "$CHROME" ]; then
  # CHROME_PROFILE picks a profile by the name Chrome's profile menu shows, such
  # as bookcreator.dev. Chrome's switch takes the profile's directory instead,
  # and makes a new, empty profile for a directory that does not exist, so look
  # the name up in Local State and otherwise leave the choice to Chrome.
  profile=()
  if [ -n "${CHROME_PROFILE:-}" ]; then
    for state in /mnt/c/Users/*/AppData/Local/Google/Chrome/"User Data"/"Local State"; do
      dir=$(jq -r --arg name "$CHROME_PROFILE" \
        'first(.profile.info_cache | to_entries[] | select(.value.name == $name) | .key) // empty' \
        "$state" 2>/dev/null) || true
      if [ -n "$dir" ]; then
        profile=("--profile-directory=$dir")
        break
      fi
    done
    if [ ${#profile[@]} -eq 0 ]; then
      echo "open-browser: no Chrome profile named $CHROME_PROFILE; using Chrome's last one." >&2
    fi
  fi
  exec "$CHROME" "${profile[@]}" "$@"
fi

# Not WSL: hand off to a real xdg-open. Skip our own shim (scripts/xdg-open.sh),
# which execs straight back into this script and would otherwise loop forever.
while read -r candidate; do
  [ -n "$candidate" ] || continue
  if grep -q 'open-browser-shim' "$candidate" 2>/dev/null; then
    continue
  fi
  exec "$candidate" "$@"
done < <(type -aP xdg-open 2>/dev/null || true)

echo "No suitable browser found." >&2
exit 1
