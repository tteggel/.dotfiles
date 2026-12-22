{ pkgs, lib, claude-code, extraInputs, mcp, agentDirenv, agentPermissions, work }: let
  # Claude Code runs on two logins, each in its own config directory: the
  # personal account everywhere except work repositories, the work account in
  # them (work-dir in home/work.nix). CLAUDE_CONFIG_DIR moves everything with
  # it: settings.json, .credentials.json, .claude.json (account, trust, MCP),
  # sessions and auto memory (projects/), skills and plugins. Managed settings
  # in /etc/claude-code apply to both.
  #
  # Neither profile uses Claude's default ~/.claude. Cursor, which runs in work
  # repositories, always reads ~/.claude/skills (recursively) and the hooks and
  # permissions in ~/.claude/settings.json (home/cursor.nix). Kept empty,
  # ~/.claude gives work Cursor nothing personal, and a claude started without
  # this wrapper finds no login rather than either account's.
  #
  # Both profiles get the same skills, from home/skills.nix. The claude.ai
  # skill sync is off (syncClaudeAiSkills in config/claude/settings.json): it
  # gave only the account that has it a different set from every other agent.
  #
  # Both profiles also get Rex's SessionStart hook (config/claude/settings.json,
  # as `rex skill setup` writes it). It reports each session to its Rex
  # terminal as `claude --resume <id>`, so the session comes back after a Rex
  # server restart; see config/rex/init.lua. It adds a short note on the Rex
  # environment to each session, and does nothing outside Rex.
  profiles = {
    personal = {
      dir = ".claude-personal";
      overlay = ../config/claude/personal.json;
    };
    work = {
      dir = ".claude-work";
      # Rules for the auto mode classifier; see home/work.nix. "$defaults"
      # keeps Claude's built-in rules in each list.
      overlay = pkgs.writeText "claude-work.json" (builtins.toJSON {
        autoMode = {
          environment = [ "$defaults" ] ++ work.approval.environment;
          allow = [ "$defaults" ] ++ work.approval.allow;
          soft_deny = [ "$defaults" ] ++ work.approval.block;
        };
      });
    };
  };

  # With CLAUDE_CONFIG_DIR set, the global state file is inside the directory.
  caseArm = name: profile:
    ''${name}) export CLAUDE_CONFIG_DIR="$HOME/${profile.dir}"; state="$CLAUDE_CONFIG_DIR/.claude.json" ;;'';
in {
  # `extraInputs` go on the PATH of everything Claude runs (doc-skill tools).
  #
  # `=` form is required: --mcp-config is variadic and would otherwise consume
  # subsequent positional args as additional config files.
  #
  # `--effort xhigh` rather than CLAUDE_CODE_EFFORT_LEVEL=xhigh: the env var
  # is consulted ahead of everything else and pins the session, so /effort
  # just refuses ("Not applied: CLAUDE_CODE_EFFORT_LEVEL=xhigh overrides
  # effort this session"). The flag only seeds the session's starting level,
  # leaving /effort free to change it. The `effortLevel` setting is not an
  # option either: /effort saves its pick there, so later sessions would start
  # at whatever level was picked last instead of xhigh.
  # An explicit `claude --effort high` replaces this default.
  #
  # Claude Code itself stays off PATH, so `claude` there is this wrapper. Rex
  # resumes a session with the `claude` on the PATH Claude ran with; finding
  # Claude Code's own would skip everything here and pin its version.
  wrapper = pkgs.writeShellApplication {
    name = "claude";
    runtimeInputs = extraInputs;
    text = ''
      # The profile follows the directory Claude starts in, never the
      # environment it inherits, so a shell opened from a work session still
      # gets the personal login in a personal repository. CLAUDE_PROFILE=work
      # or =personal overrides it.
      profile=''${CLAUDE_PROFILE:-}
      if [ -z "$profile" ]; then
        if ${work.workDir}/bin/work-dir; then profile=work; else profile=personal; fi
      fi
      case "$profile" in
        ${lib.concatStringsSep "\n" (lib.mapAttrsToList caseArm profiles)}
        *) echo "claude: CLAUDE_PROFILE=$profile; use ${lib.concatStringsSep " or " (lib.attrNames profiles)}" >&2; exit 2 ;;
      esac

      # Refuse a stored login that belongs to the other profile. The work
      # account is known only by its hash (home/work.nix). `claude auth ...`
      # still runs, so the wrong login can be logged out.
      if [ "''${1:-}" != auth ]; then
        email=$(${pkgs.jq}/bin/jq -r '.oauthAccount.emailAddress // empty' "$state" 2>/dev/null || true)
        if [ -n "$email" ]; then
          hash=$(printf '%s' "''${email,,}" | ${pkgs.coreutils}/bin/sha256sum)
          want=personal
          if [ "''${hash%% *}" = ${work.claudeAccountSha256} ]; then want=work; fi
          if [ "$want" != "$profile" ]; then
            echo "claude: the $profile profile is logged in as $email, a $want account." >&2
            echo "Run \`claude auth logout\` here, then \`claude\` and log in with the $profile account." >&2
            exit 1
          fi
        fi
      fi

      # Agents get bash, not the login shell (home/shell.nix): the Bash tool
      # and anything it starts through $SHELL. The direnv loader is bash too.
      export SHELL=${pkgs.bashInteractive}/bin/bash
      export CLAUDE_CODE_SHELL=$SHELL
      # Load each project's direnv environment before every Bash command.
      export CLAUDE_ENV_FILE=${agentDirenv.loader}

      # Rex resumes a session with the flags it had, so these can already be in
      # the arguments. Leave out the earlier ones: they would pile up with each
      # restart, and Claude won't start if an MCP config has been collected.
      deny=--disallowedTools=${lib.escapeShellArg (lib.concatStringsSep "," agentPermissions.claudeDeny)}
      effort=(--effort xhigh)
      args=()
      for arg; do
        case "$arg" in
          --mcp-config=/nix/store/*-mcp.json|"$deny") continue ;;
          --effort|--effort=*) effort=() ;;
        esac
        args+=("$arg")
      done
      exec ${claude-code}/bin/claude --mcp-config=${mcp.claudeMcpConfig} "''${effort[@]}" "''${args[@]}" "$deny"
    '';
  };

  # Claude Code writes settings.json itself: /effort, /model and /config save
  # defaults there, and an "always allow" answer appends to permissions.allow.
  # Each write is staged as a sibling temp file, so a home.file symlink into
  # the store fails the whole command with EROFS ("Failed to set effort level:
  # ... EROFS: read-only file system"). Install a real, writable copy instead
  # and merge config/claude/settings.json and the profile's overlay over
  # whatever Claude Code has accumulated: the pins win, its own keys survive. A
  # key dropped from the pins lingers in the copy until it is deleted there by
  # hand. A copy jq cannot read is replaced by the pins alone.
  settingsActivation = ''
    merge_settings() { ${pkgs.jq}/bin/jq -s 'reduce .[] as $x ({}; . * $x)' "$@"; }
  '' + lib.concatStrings (lib.mapAttrsToList (name: profile: let
    pins = "${../config/claude/settings.json} ${profile.overlay}";
  in ''
    settings="$HOME/${profile.dir}/settings.json"
    install -d "$(dirname "$settings")"
    { [ -f "$settings" ] && [ ! -L "$settings" ] && merge_settings "$settings" ${pins}; } > "$settings.new" \
      || merge_settings ${pins} > "$settings.new"
    chmod 0644 "$settings.new"
    mv -f "$settings.new" "$settings"
  '') profiles);

  # User-level instructions for the work profile; see home/work.nix.
  files.".claude-work/CLAUDE.md".text = work.agentInstructions;
}
