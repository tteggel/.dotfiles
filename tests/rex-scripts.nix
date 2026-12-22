# The Rex maintenance, project-picker and summary-strip suites stub every host
# command or need none, so they run in the build sandbox, as does loading
# config/rex/init.lua with the installed Rex (`rex config check` starts no
# server). tests/rex-workspace.py needs a live Rex server and stays a manual run.
{ pkgs, rex }: let
  src = pkgs.lib.fileset.toSource {
    root = ../.;
    fileset = pkgs.lib.fileset.unions [
      ../scripts ../tests ../config/rex/summary.py ../config/rex/command-status.zsh
      ../config/rex/init.lua
    ];
  };

  # The `claude` wrapper around a stub that records what it was started with.
  claude = (import ../home/claude.nix {
    inherit pkgs;
    inherit (pkgs) lib;
    extraInputs = [ ];
    mcp = import ../home/mcp.nix { inherit pkgs; inherit (pkgs) lib; };
    agentDirenv = import ../home/agent-direnv.nix { inherit pkgs; };
    agentPermissions = import ../home/agent-permissions.nix { inherit (pkgs) lib; };
    work = import ../home/work.nix { inherit pkgs; inherit (pkgs) lib; };
    claude-code = pkgs.writeShellScriptBin "claude" ''
      printf '%s\n' "$@" > args
      command -v claude > program
    '';
  }).wrapper;
in pkgs.runCommand "rex-scripts-check" {
  nativeBuildInputs = [ pkgs.python3 pkgs.git pkgs.jq pkgs.zsh rex ];
} ''
  export HOME=$TMPDIR
  python3 ${src}/tests/rex-maintenance.py
  python3 ${src}/tests/rex-picker.py
  python3 ${src}/tests/rex-summary.py
  # A rule Rex can't read is only a warning, and Rex leaves it out: the
  # program it names would come back as a shell after a restart.
  rex --autostart=false config check --json ${src}/config/rex/init.lua > config-check.json
  jq -e '(.diagnostics == []) and (.resume_rules_omitted == [])
    and ([.resume_rules[].name] | contains(["lazygit", "rex_summary", "codex_new", "codex_last"]))' \
    config-check.json > /dev/null \
    || { echo "config/rex/init.lua:"; jq '{diagnostics, resume_rules_omitted}' config-check.json; exit 1; }
  # After a restart Rex runs the `claude` on Claude's own PATH, with the flags
  # Claude had. That must be the wrapper, and must not repeat the wrapper's
  # flags or name an MCP config from a generation that may be gone.
  export PATH=${claude}/bin:$PATH
  claude --effort high --mcp-config=mine.json --model opus
  [ "$(cat program)" = ${claude}/bin/claude ] \
    || { echo "Rex would resume $(cat program), not the claude wrapper"; exit 1; }
  { echo --resume; echo some-id; cat args; } > expected
  mapfile -t resume < expected
  claude "''${resume[@]}" --mcp-config=/nix/store/collected-mcp.json
  diff <(sort expected) <(sort args) \
    || { echo "a resumed claude has different flags"; exit 1; }
  touch "$out"
''
