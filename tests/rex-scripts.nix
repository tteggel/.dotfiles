# The Rex maintenance and project-picker suites stub every host command, so
# they run in the build sandbox. tests/rex-workspace.py needs a live Rex server
# and stays a manual run.
{ pkgs }: let
  src = pkgs.lib.fileset.toSource {
    root = ../.;
    fileset = pkgs.lib.fileset.unions [ ../scripts ../tests ];
  };
in pkgs.runCommand "rex-scripts-check" {
  nativeBuildInputs = [ pkgs.python3 pkgs.git pkgs.jq ];
} ''
  export HOME=$TMPDIR
  python3 ${src}/tests/rex-maintenance.py
  python3 ${src}/tests/rex-picker.py
  touch "$out"
''
