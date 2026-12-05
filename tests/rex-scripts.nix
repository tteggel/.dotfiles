# The Rex maintenance, project-picker and summary-strip suites stub every host
# command or need none, so they run in the build sandbox.
# tests/rex-workspace.py needs a live Rex server and stays a manual run.
{ pkgs }: let
  src = pkgs.lib.fileset.toSource {
    root = ../.;
    fileset = pkgs.lib.fileset.unions [
      ../scripts ../tests ../config/rex/summary.py ../config/rex/command-status.zsh
    ];
  };
in pkgs.runCommand "rex-scripts-check" {
  nativeBuildInputs = [ pkgs.python3 pkgs.git pkgs.jq pkgs.zsh ];
} ''
  export HOME=$TMPDIR
  python3 ${src}/tests/rex-maintenance.py
  python3 ${src}/tests/rex-picker.py
  python3 ${src}/tests/rex-summary.py
  touch "$out"
''
