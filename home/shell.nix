{ config, ... }: {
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
  # The same for Java, whose servers (the Firebase emulators among them) also
  # bind dual-stack [::] by default. The JVM notes the variable on stderr.
  home.sessionVariables.JAVA_TOOL_OPTIONS =
    "-Djava.net.preferIPv4Stack=true\${JAVA_TOOL_OPTIONS:+ $JAVA_TOOL_OPTIONS}";

  # Two shells: zsh is the login shell people type in, and bash is the shell
  # agents get, since they write bash. Each agent wrapper sets SHELL to bash
  # (home/agents.nix). Both load the session variables, so environment belongs
  # there; interactive settings go in zsh. Bash stays plain: no aliases, so
  # an agent's ls, cat, grep and find are the real ones.
  programs.bash.enable = true;

  programs.zsh = {
    enable = true;
    # Preserve the existing layout when home.stateVersion 26.05 changes the
    # default to $XDG_CONFIG_HOME/zsh.
    dotDir = config.home.homeDirectory;
    enableCompletion = true;
    autosuggestion.enable = true;
    syntaxHighlighting.enable = true;
    history.path = "$HOME/.zsh_history";

    shellAliases = {
      ls = "eza";
      ll = "eza -l --git";
      la = "eza -la --git";
      lt = "eza -T --git-ignore";
      cat = "bat --paging=never";
      grep = "rg";
      find = "fd";
    };

    initContent = ''
      # Emacs mode (enables Ctrl+A/E/K/U/W/R/L, Alt+D/B/F, etc.)
      bindkey -e

      # Word navigation
      bindkey '\e[1;5D' backward-word          # Ctrl+Left
      bindkey '\e[1;5C' forward-word           # Ctrl+Right
      bindkey '\e[1;3D' backward-word          # Alt+Left
      bindkey '\e[1;3C' forward-word           # Alt+Right

      # Line navigation
      bindkey '\e[H'  beginning-of-line        # Home (normal mode)
      bindkey '\eOH'  beginning-of-line        # Home (application mode)
      bindkey '\e[F'  end-of-line              # End (normal mode)
      bindkey '\eOF'  end-of-line              # End (application mode)

      # Deletion
      bindkey '\e[3~'   delete-char            # Delete
      bindkey '\e[3;5~' kill-word              # Ctrl+Delete
      bindkey '\e^?'    backward-kill-word     # Alt+Backspace
      bindkey '^H'      backward-kill-word     # Ctrl+Backspace (WT sends bare ^H)

      # History
      bindkey '\e[1;2A' up-line-or-history     # Shift+Up
      bindkey '\e[1;2B' down-line-or-history   # Shift+Down
      bindkey '\e[1;2D' backward-word          # Shift+Left
      bindkey '\e[1;2C' forward-word           # Shift+Right
    '';
  };
}
