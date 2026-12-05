{ pkgs }: let
  # How long a cached load is reused. A devshell's shellHook runs only when the
  # project loads, and one work repository's hook refreshes a registry token
  # that lasts about an hour, so long sessions still reload now and then.
  cacheMinutes = 30;
in rec {
  # Loads the direnv environment for the working directory into the current
  # shell, so agents get each project's devshell without having to work out
  # `nix develop`. Direct workspace launches bypass the interactive prompt, so
  # direnv's prompt hook never runs for them. Claude pastes this into every
  # Bash command (CLAUDE_ENV_FILE); the bash Codex runs each command in sources
  # it at startup (BASH_ENV, put back by `bash` below). direnv re-evaluates
  # when flake.nix, flake.lock or .envrc change.
  #
  # Neither agent keeps exported variables from one command to the next, so
  # every command would load the project from scratch: seconds for a flake,
  # plus whatever its shellHook does. Loads are cached instead, in
  # $XDG_RUNTIME_DIR/agent-direnv (or /tmp/agent-direnv-$UID where that is
  # read-only, as in Codex's sandbox), and direnv's own check decides whether
  # a cached load is still current.
  loader = pkgs.writeText "agent-direnv.sh" ''
    # Codex's outer shell sources its shell snapshot after this, which resets
    # PATH. The `exec bash -c` that shell ends with sources this again and loads.
    # Only a sourced file can return. Pasted into Claude's command instead, this
    # text is itself in the command and would match.
    if [ -n "''${BASH_SOURCE-}" ]; then
      case ''${BASH_EXECUTION_STRING-} in
        *shell_snapshots/*) return 0 ;;
      esac
    fi

    __agent_direnv() {
      # The caller's errexit, nounset, xtrace, allexport and so on stay off
      # until this returns. Locals carry a prefix so that a devshell variable
      # such as `out` can't land in one.
      local -
      set +aCeux +o pipefail
      local __ad_direnv=${pkgs.direnv}/bin/direnv __ad_dir __ad_rc= __ad_cache= \
        __ad_file= __ad_line= __ad_check= __ad_out= __ad_status=0 __ad_hit= __ad_tmp

      # PATH no longer contains the PATH of the last load (a snapshot reset
      # it, say), so direnv's record of what it loaded is stale: load from
      # scratch. A PATH that only grew, as in a bash that an npm or yarn script
      # starts with node_modules/.bin in front, keeps the load, and direnv only
      # checks for changes. Yarn adds a new temporary directory each run, so a
      # cache keyed by PATH would never help there.
      if [ -z "''${AGENT_DIRENV_PATH-}" ] || [[ :$PATH: != *:"$AGENT_DIRENV_PATH":* ]]; then
        unset DIRENV_DIR DIRENV_FILE DIRENV_DIFF DIRENV_WATCHES NIX_DIRENV_DID_FALLBACK
      fi

      # The .envrc direnv will use, found the way direnv finds it.
      __ad_dir=$PWD
      while :; do
        if [ -f "$__ad_dir/.envrc" ]; then __ad_rc=$__ad_dir/.envrc; break; fi
        [ -n "$__ad_dir" ] || break
        __ad_dir=''${__ad_dir%/*}
      done

      # A cached load is the `direnv export bash` output from a given starting
      # point: this .envrc, this PATH, any load this shell inherited and this
      # direnv. Only this user can read the cache.
      if [ -n "$__ad_rc" ]; then
        if [ -n "''${XDG_RUNTIME_DIR-}" ] && [ -w "$XDG_RUNTIME_DIR" ]; then
          __ad_cache=$XDG_RUNTIME_DIR/agent-direnv
        else
          __ad_cache=''${TMPDIR:-/tmp}/agent-direnv-$UID
        fi
        [ -d "$__ad_cache" ] || ${pkgs.coreutils}/bin/mkdir -m 700 "$__ad_cache" 2>/dev/null
        if [ -d "$__ad_cache" ] && [ ! -L "$__ad_cache" ] && [ -O "$__ad_cache" ] \
          && __ad_file=$(printf '%s\n' "$__ad_direnv" "$__ad_rc" "$PATH" "''${DIRENV_FILE-}" \
            "''${DIRENV_WATCHES-}" "''${DIRENV_DIFF-}" | ${pkgs.coreutils}/bin/sha256sum); then
          __ad_file=$__ad_cache/''${__ad_file%% *}
        else
          __ad_file=
        fi
      fi

      # Apply a cached load from the last ${toString cacheMinutes} minutes in a
      # subshell and let direnv check it. It prints nothing when no watched file
      # (.envrc, flake.nix, flake.lock, the allow and deny records) has changed,
      # and the cached load is applied here. Otherwise the check has just
      # reloaded the project: fold the cached load and that reload into one
      # script from this shell's environment, rather than load a second time.
      if [ -n "$__ad_file" ] && [ -f "$__ad_file" ] && IFS= read -r __ad_line 2>/dev/null <"$__ad_file" \
        && [[ ''${__ad_line#\# } =~ ^[0-9]+$ ]] \
        && (( EPOCHSECONDS - ''${__ad_line#\# } < ${toString (cacheMinutes * 60)} )); then
        # BASH_ENV= stops direnv's own bash from sourcing this file again.
        __ad_check=$(. "$__ad_file" && BASH_ENV= DIRENV_LOG_FORMAT= "$__ad_direnv" export bash)
        __ad_status=$?
        if [ -z "$__ad_check" ] && [ "$__ad_status" = 0 ]; then
          . "$__ad_file"
          __ad_hit=1
        elif [ -n "$__ad_check" ]; then
          __ad_out=$(DIRENV_LOG_FORMAT= "$__ad_direnv" apply_dump <(
            . "$__ad_file" && eval "$__ad_check" && DIRENV_LOG_FORMAT= "$__ad_direnv" dump
          )) || __ad_out=
        fi
      fi
      if [ -z "$__ad_hit" ] && [ -z "$__ad_out" ]; then
        __ad_out=$(BASH_ENV= DIRENV_LOG_FORMAT= "$__ad_direnv" export bash)
        __ad_status=$?
      fi
      eval "$__ad_out"
      export AGENT_DIRENV_PATH="$PATH"

      # Cache a successful load: write a private temporary file and rename it,
      # so concurrent commands see the old load or the new one, never part of
      # one. A blocked .envrc or a devshell that failed to evaluate isn't
      # cached, so later commands still report it and retry.
      if [ -n "$__ad_out" ] && [ -n "$__ad_file" ]; then
        if [ "$__ad_status" = 0 ] && [ -z "''${NIX_DIRENV_DID_FALLBACK-}" ]; then
          if __ad_tmp=$(${pkgs.coreutils}/bin/mktemp "$__ad_cache/.tmp.XXXXXXXX" 2>/dev/null); then
            if printf '# %s\n%s\n' "$EPOCHSECONDS" "$__ad_out" >"$__ad_tmp"; then
              ${pkgs.coreutils}/bin/mv -f "$__ad_tmp" "$__ad_file"
            else
              ${pkgs.coreutils}/bin/rm -f "$__ad_tmp"
            fi
            ${pkgs.findutils}/bin/find "$__ad_cache" -mindepth 1 -maxdepth 1 -type f \
              -mmin +${toString cacheMinutes} -delete 2>/dev/null
          fi
        elif [ -f "$__ad_file" ]; then
          ${pkgs.coreutils}/bin/rm -f "$__ad_file"
        fi
      fi

      # nix-direnv keeps the previous devshell when evaluation fails, e.g. in
      # Codex's sandbox, which can't reach the nix daemon.
      if [ -n "''${NIX_DIRENV_DID_FALLBACK-}" ]; then
        echo "direnv: couldn't re-evaluate this project's devshell, so this command has the previous one. Run \`direnv exec . true\` outside the sandbox to rebuild it or see the error." >&2
      fi
      return 0
    }
    __agent_direnv
    unset -f __agent_direnv
  '';

  # Codex removes BASH_ENV from the environment of the commands it runs, even
  # when shell_environment_policy sets it. It runs them with whichever bash is
  # first on its PATH (NixOS-WSL's login shell is a `wrapper` binary it
  # doesn't recognise), so the codex wrapper puts this one first: it restores
  # BASH_ENV and execs the real bash. bashInteractive because Codex's shell
  # snapshot needs compgen.
  bash = pkgs.runCommand "agent-bash" {
    nativeBuildInputs = [ pkgs.makeBinaryWrapper ];
  } ''
    makeBinaryWrapper ${pkgs.bashInteractive}/bin/bash $out/bin/bash \
      --set-default BASH_ENV ${loader}
  '';
}
