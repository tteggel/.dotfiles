{ pkgs, lib, codex, extraInputs, mcp, agentDirenv }: let
  # Codex status line, mirroring scripts/claude-statusline.sh so both CLIs read
  # the same. Item vocabulary is codex 0.147.0's; `status_line` REPLACES the
  # default list rather than extending it, so run-state is listed explicitly to
  # keep the spinner.
  statusLineItems = [
    "project-name"
    "git-branch"
    "run-state"
    "model-with-reasoning"
    "context-remaining"
    "total-input-tokens"
    "total-output-tokens"
    "five-hour-limit"
    "weekly-limit"
  ];

  # Auto-compact when the full active context reaches 256k tokens. Unlike
  # Claude's `autoCompactWindow`, this is a literal trigger rather than a
  # capacity from which the runtime subtracts its own headroom. Codex ships no
  # default of its own (`auto_compact_token_limit` is null for every entry in
  # `codex debug models`), so without this compaction waits for the model's own
  # window -- 272k on the current models. The companion
  # `model_auto_compact_token_limit_scope` defaults to `total`, i.e. the whole
  # prompt including the fixed prefix, which is what the status line's
  # `context-remaining` item counts down.
  autoCompactTokenLimit = 256000;

  # Default model and effort. Plan mode keeps a separate effort, so it is set
  # as well.
  # `-c` outranks config.toml, so each launch starts here even after /model
  # saves a different pick there.
  model = "gpt-6.2-sol";
  reasoningEffort = "xhigh";

  # Passed as `-c` rather than written to ~/.codex/config.toml. home-manager's
  # home.file installs read-only nix-store symlinks, and Codex writes that file
  # itself (per-project trust_level entries, the tui.model_availability_nux
  # counters), so it has to stay writable. Keeping it out of the repo also keeps
  # the project paths it records out of a public repository.
  overrides = [
    "model=${builtins.toJSON model}"
    "model_reasoning_effort=${builtins.toJSON reasoningEffort}"
    "plan_mode_reasoning_effort=${builtins.toJSON reasoningEffort}"
    # Leave scrolling and mouse selection to Rex, which copies on release. Codex's fullscreen transcript captures selection and
    # requires an explicit copy instead.
    "tui.fullscreen_transcript=false"
    ''tui.alternate_screen="never"''
    "tui.status_line=${builtins.toJSON statusLineItems}"
    "model_auto_compact_token_limit=${toString autoCompactTokenLimit}"
  ];
in {
  # `extraInputs` go on the PATH of everything Codex runs (doc-skill tools).
  wrapper = pkgs.writeShellApplication {
    name = "codex";
    # agentDirenv.bash first: Codex runs commands with the first bash on PATH
    # (home/agent-direnv.nix). SHELL names it too, for what those commands
    # start: agents get bash, not the login shell (home/shell.nix).
    runtimeInputs = [ agentDirenv.bash codex ] ++ extraInputs;
    # Codex runs as this script's child, not in its place: Codex makes itself
    # undumpable, so Rex cannot read its program file, environment or
    # directory, and would not trust it to come back after a server restart.
    # This script, in front of it in the same process group, is the `codex`
    # that config/rex/init.lua's codex resume rules detect. Ctrl+C and a
    # hang-up still reach Codex, and its exit status is the script's.
    text = ''
      export SHELL=${agentDirenv.bash}/bin/bash
      codex ${lib.escapeShellArgs (lib.concatMap (kv: [ "-c" kv ]) (mcp.codexConfig ++ overrides))} "$@"
    '';
  };
}
