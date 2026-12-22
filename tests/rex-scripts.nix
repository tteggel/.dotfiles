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
  touch "$out"
''
