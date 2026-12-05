{ pkgs, lib, cursor-agent, extraInputs, mcp, agentPermissions, work }: let
  # Cursor's CLI agent runs only in work repositories, on the work login,
  # so it has one config directory. Facts below
  # are from cursor-agent 2026.11.22's bundle.
  #
  # Login: no keyring on WSL (no secret-tool), so the token falls back to
  # ~/.config/cursor/auth.json. AGENT_CLI_CREDENTIAL_STORE=file would say so
  # explicitly, but the launcher then drops --use-system-ca.
  #
  # Cursor also reads Claude's and Codex's files: skills under ~/.claude/skills
  # and ~/.codex/skills (recursively), hooks and permissions in
  # ~/.claude/settings.json, and CLAUDE.md in repositories. No setting turns
  # that off for an authenticated session, so neither Claude profile lives in
  # ~/.claude (home/claude.nix). It gets the shared skills from
  # ~/.agents/skills (home/skills.nix).

  # Merged into cli-config.json on every activation; see settingsSeed.
  pins = {
    # The server-side classifier ("Smart Auto") runs safe tool calls and asks
    # about the rest: the counterpart of Claude's auto mode. Cursor falls back
    # to the allowlist when the account or team doesn't offer it.
    approvalMode = "auto-review";
    # "static" turns off the self-updater, which would otherwise download new
    # versions to ~/.local/share/cursor-agent and link them into ~/.local/bin.
    channel = "static";
    # No "Made with Cursor" trailers, as Claude's attribution settings.
    attribution = {
      attributeCommitsToAgent = false;
      attributePRsToAgent = false;
    };
  };
in {
  # CURSOR_CONFIG_DIR pins cli-config.json and permissions.json to ~/.cursor,
  # beside mcp.json and rules/, which Cursor always reads from there. Without
  # it they would move to ~/.config/cursor if XDG_CONFIG_HOME were ever set.
  wrapper = pkgs.writeShellApplication {
    name = "cursor-agent";
    runtimeInputs = [ cursor-agent ] ++ extraInputs;
    text = ''
      export CURSOR_CONFIG_DIR="$HOME/.cursor"
      # Cursor runs commands in $SHELL when it names bash or zsh. Agents get
      # bash, not the login shell (home/shell.nix).
      export SHELL=${pkgs.bashInteractive}/bin/bash
      exec cursor-agent "$@"
    '';
  };

  files = {
    # Cursor reads ~/.cursor/mcp.json and never writes it. Servers in the
    # user file need no approval; a repository's .cursor/mcp.json does.
    ".cursor/mcp.json".source = mcp.cursorMcpConfig;
    # Guidance for auto-review's classifier, read but not written by Cursor. A
    # team configuration in Cursor's dashboard overrides it.
    ".cursor/permissions.json".text = builtins.toJSON {
      autoReview = {
        allow_instructions = work.approval.environment ++ work.approval.allow;
        block_instructions = work.approval.block;
      };
    };
    ".cursor/rules/approval-classifier.mdc".text = ''
      ---
      description: Keep commands readable by the approval classifier
      alwaysApply: true
      ---

    '' + work.agentInstructions;
  };

  # Cursor rewrites cli-config.json itself (model choice, approvals, caches),
  # through a temp file renamed over it, so it must stay a real file. Merge the
  # pins over it and add the PAM denies to whatever it holds; allow rules that
  # "always allow" answers saved are kept.
  settingsSeed = ''
    config="$HOME/.cursor/cli-config.json"
    install -d "$(dirname "$config")"
    current='{}'
    if [ -f "$config" ] && [ ! -L "$config" ] && ${pkgs.jq}/bin/jq -e 'type == "object"' "$config" >/dev/null 2>&1; then
      current=$(cat "$config")
    fi
    printf '%s' "$current" | (umask 077; ${pkgs.jq}/bin/jq \
      --argjson pins ${lib.escapeShellArg (builtins.toJSON pins)} \
      --argjson deny ${lib.escapeShellArg (builtins.toJSON agentPermissions.cursorDeny)} \
      '. * $pins
       | .permissions.allow = (.permissions.allow // [])
       | .permissions.deny = ((.permissions.deny // []) + $deny | unique)' > "$config.new")
    mv -f "$config.new" "$config"
  '';
}
