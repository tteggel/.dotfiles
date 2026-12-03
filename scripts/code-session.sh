# Work repos (work-dir, home/work.nix) run Cursor in place of Codex, and their
# Claude pane picks the work login. session-picker makes the same choice for
# the sessions it starts.
layout=~/.config/zellij/layouts/code.kdl
if work-dir; then layout=~/.config/zellij/layouts/code-work.kdl; fi

if [ -z "${ZELLIJ:-}" ]; then
  zellij --layout "$layout"
else
  zellij action new-tab --layout "$layout" --cwd "$(pwd)" --name code
  zellij action go-to-previous-tab
  zellij action close-tab
fi

