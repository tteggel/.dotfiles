{ config, lib, ... }: {
  programs.helix = {
    enable = true;
    defaultEditor = true;
    # Match the One Dark palette used by Starship and Rex.
    settings.theme = "onedark";
  };

  programs.git.settings.core.editor = "hx";

  # Consomme's localhost relay can't forward Node's default dual-stack [::]
  # listener (microsoft/WSL#41860), so dev servers that call listen(port) are
  # unreachable from Windows browsers. This preload makes them bind IPv4. A
  # session variable reaches every login shell, including the ones Rex starts
  # its pane commands through, and so every Node process started from them.
  xdg.configFile."node/ipv4-listen.js".source = ../config/node/ipv4-listen.js;
  home.sessionVariables.NODE_OPTIONS =
    "--require=${config.xdg.configHome}/node/ipv4-listen.js\${NODE_OPTIONS:+ $NODE_OPTIONS}";

  # bash rather than zsh: agents write bash, and run their commands in it.
  programs.bash = {
    enable = true;
    historySize = 10000;
    historyControl = [ "ignoredups" "ignorespace" ];

    shellAliases = {
      ls = "eza";
      ll = "eza -l --git";
      la = "eza -la --git";
      lt = "eza -T --git-ignore";
      cat = "bat --paging=never";
      grep = "rg";
      find = "fd";
    };
    # Claude Code builds its Bash tool's shell from an interactive bash, so it
    # would get these too and run eza, bat, rg and fd, which take different
    # flags, in place of ls, cat, grep and find. It sets CLAUDECODE in that
    # shell. .bashrc defines the aliases before initExtra.
    initExtra = ''
      if [[ -n ''${CLAUDECODE-} ]]; then
        unalias ${lib.concatStringsSep " " (builtins.attrNames config.programs.bash.shellAliases)}
      fi

      # Append each command to the history file as it runs, so every open
      # shell's history reaches new ones.
      PROMPT_COMMAND="history -a''${PROMPT_COMMAND:+; $PROMPT_COMMAND}"
    '';
  };
}
