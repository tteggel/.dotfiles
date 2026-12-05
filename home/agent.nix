# The yoloixos sandbox user: the shared base and agents, and a first-login
# flow that clones one repository with a fine-grained token.
{ pkgs, lib, ... }: let
  gh-sandbox-token = pkgs.writeShellApplication {
    name = "gh-sandbox-token";
    runtimeInputs = [ pkgs.jq ];
    text = builtins.readFile ../scripts/gh-sandbox-token.sh;
  };
in {
  imports = [ ./base.nix ./agents.nix ];

  home.packages = [
    (pkgs.writeShellApplication {
      name = "init-yolo";
      runtimeInputs = [ pkgs.gh gh-sandbox-token ];
      text = builtins.readFile ../scripts/init-yolo.sh;
    })
  ];

  # Tested here rather than in init-yolo, so a finished init costs no process.
  programs.zsh.initContent = ''
    [ -d "$HOME/.init-yolo-completed" ] || init-yolo

    if [ -f "$HOME/.config/github-token.env" ]; then
      source "$HOME/.config/github-token.env"
    fi

    if [ -z "''${GITHUB_TOKEN-}" ]; then
      echo -e "\033[0;33mWarning: GITHUB_TOKEN is not set. Git auth will fail.\033[0m"
    fi

    printf '\033[1;31m\n%s\033[0m\n' ${lib.escapeShellArg ''
                   _       _
       _   _  ___ | | ___ (_)_  _____  ___
      | | | |/ _ \| |/ _ \| \ \/ / _ \/ __|
      | |_| | (_) | | (_) | |>  < (_) \__ \
       \__, |\___/|_|\___/|_/_/\_\___/|___/
       |___/
    ''}

    # Auto-cd into the cloned repo if it's the only thing in src
    if [ "$PWD" = "$HOME" ] && [ -d "$HOME/src" ]; then
      repos=("$HOME/src"/*)
      if [ ''${#repos[@]} -eq 1 ] && [ -d "''${repos[0]}" ]; then
        cd "''${repos[0]}"
      fi
    fi
  '';

  programs.git.settings.user = {
    name = "YOLO Agent";
    email = "agent@yolo.local";
  };
}
