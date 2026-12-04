SRC_ROOT="$HOME/src/github.com"

# Recent project directories, independent of the running Rex server.
# One absolute path per line, most-recent first.
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/session-picker"
RECENT_FILE="$STATE_DIR/recent"

# Push a project dir onto the MRU list (deduped, most-recent first, capped).
# Best-effort: never abort the picker if state can't be written. Don't record
# $HOME as a project.
record_recent() {
  local dir="$1" tmp
  [ -n "$dir" ] || return 0
  [ "$dir" = "$HOME" ] && return 0
  mkdir -p "$STATE_DIR" 2>/dev/null || return 0
  tmp=$(mktemp "$STATE_DIR/.recent.XXXXXX" 2>/dev/null) || return 0
  {
    printf '%s\n' "$dir"
    [ -f "$RECENT_FILE" ] && grep -vxF "$dir" "$RECENT_FILE"
  } 2>/dev/null | awk 'NF && !seen[$0]++' | head -n 50 > "$tmp" || true
  if [ -s "$tmp" ]; then
    mv -f "$tmp" "$RECENT_FILE" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
  else
    rm -f "$tmp" 2>/dev/null || true
  fi
  if command -v zoxide >/dev/null 2>&1; then
    zoxide add "$dir" 2>/dev/null || true
  fi
}

if [ "${1:-}" = "--record" ]; then
  record_recent "${2:-}"
  exit 0
fi

# The menu runs in a floating terminal created by code_project. Shell entry
# opens that action; recording history also works outside a Rex terminal.
: "${REX_BLOCK:?Run session-picker inside a Rex terminal}"
case "${1:-}" in
  "") exec rex 'do' --block "$REX_BLOCK" code_project ;;
  --pick) ;;
  *) echo "Usage: session-picker [--pick SESSION CLIENT | --record DIR]" >&2; exit 2 ;;
esac

picker_session="${2:?Picker needs its session ID}"
picker_client="${3:-}"
picker_client_args=()
if [ -n "$picker_client" ]; then picker_client_args=(--client "$picker_client"); fi

open_project() {
  rex "${picker_client_args[@]}" 'do' --session "$picker_session" --block "$REX_BLOCK" \
    code_project_open cwd="$1" client_id="$picker_client"
}

find_project() {
  local dir
  dir=$(zoxide query -i 2>/dev/null) || return 1
  open_project "$dir"
}

clone_gh_repo() {
  local repos org_repos all_repos repo owner name target
  repos=$(gh repo list --limit 50 --json nameWithOwner,updatedAt --jq 'sort_by(.updatedAt) | reverse | .[].nameWithOwner' 2>&1) || {
    echo "Failed to fetch repos: $repos" >&2
    echo "Check 'gh auth status'" >&2
    read -r -n 1 </dev/tty || true
    return 1
  }

  org_repos=""
  for org in $(gh org list 2>/dev/null); do
    org_repos="$org_repos
$(gh repo list "$org" --limit 50 --json nameWithOwner,updatedAt --jq 'sort_by(.updatedAt) | reverse | .[].nameWithOwner' 2>/dev/null)"
  done

  all_repos=$(printf '%s\n%s' "$repos" "$org_repos" | sed '/^$/d' | sort -u)

  if [ -z "$all_repos" ]; then
    echo "No repos found." >&2
    read -r -n 1
    return 1
  fi

  repo=$(echo "$all_repos" | fzf --prompt="GitHub repo> " --height="100%" --reverse) || return 0

  owner=$(dirname "$repo")
  name=$(basename "$repo")
  target="$SRC_ROOT/$owner/$name"

  if [ -d "$target" ]; then
    open_project "$target"
  else
    mkdir -p "$SRC_ROOT/$owner"
    gh repo clone "$repo" "$target" || return 1
    open_project "$target"
  fi
}

clone_remote() {
  local url name target
  printf "Remote URL: "
  read -r url </dev/tty || true
  [ -z "$url" ] && return 1

  name=$(basename "$url" .git)
  target="$HOME/src/$name"

  if [ -d "$target" ]; then
    open_project "$target"
  else
    git clone "$url" "$target" || return 1
    open_project "$target"
  fi
}

entries=""
declare -A shown=()
if [ -f "$RECENT_FILE" ]; then
  while IFS= read -r dir; do
    [ -d "$dir" ] || continue
    [ -z "${shown[$dir]:-}" ] || continue
    shown["$dir"]=1
    label="${dir#"$SRC_ROOT/"}"
    if [ "$label" = "$dir" ] && [[ "$dir" == "$HOME/"* ]]; then label="~${dir#"$HOME"}"; fi
    entries+="recent:$dir"$'\t'"$label"$'\n'
  done < "$RECENT_FILE"
fi
entries+="cmd:new"$'\t'"[+] Find local project  (Ctrl+N)"$'\n'
entries+="cmd:clonegh"$'\t'"[+] Clone GitHub repo   (Ctrl+G)"$'\n'
entries+="cmd:cloneremote"$'\t'"[+] Clone remote        (Ctrl+U)"$'\n'
entries+="cmd:current"$'\t'"[+] Open current directory ($PWD)"$'\n'
entries+="cmd:sessions"$'\t'"[↔] Rex sessions        (Ctrl+R)"$'\n'
pick=$(printf '%s' "$entries" | fzf --prompt="Rex project> " --height=100% --reverse \
  --header="Recent projects · Enter open · Esc close" \
  --delimiter=$'\t' --with-nth=2 \
  --bind "ctrl-n:become(echo cmd:new)" \
  --bind "ctrl-g:become(echo cmd:clonegh)" \
  --bind "ctrl-u:become(echo cmd:cloneremote)" \
  --bind "ctrl-r:become(echo cmd:sessions)") || exit 0
id="${pick%%$'\t'*}"
case "$id" in
  recent:*)       open_project "${id#recent:}" ;;
  cmd:new)        find_project ;;
  cmd:clonegh)    clone_gh_repo ;;
  cmd:cloneremote) clone_remote ;;
  cmd:current)    open_project "$PWD" ;;
  cmd:sessions)   rex "${picker_client_args[@]}" 'do' --session "$picker_session" --block "$REX_BLOCK" session.switch ;;
esac
