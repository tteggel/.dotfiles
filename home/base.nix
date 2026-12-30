# Shell, Git, Nix and CLI tools shared by the personal (home/home.nix) and
# sandbox (home/agent.nix) profiles.
{ pkgs, lib, inputs, ... }: let
  nixSettings = import ../nixos/nix-settings.nix { inherit lib inputs; };
  open-browser = pkgs.writeShellApplication {
    name = "open-browser";
    runtimeInputs = [ pkgs.jq ];
    text = builtins.readFile ../scripts/open-browser.sh;
  };
  # Tools that exec `xdg-open` directly (ignoring $BROWSER) get a working one.
  # runtimeInputs pins open-browser by store path, so this does not depend on
  # the user profile being on PATH.
  xdg-open = pkgs.writeShellApplication {
    name = "xdg-open";
    runtimeInputs = [ open-browser ];
    text = builtins.readFile ../scripts/xdg-open.sh;
  };
in {
  imports = [ ./shell.nix ];

  home.stateVersion = "26.05";

  nix = {
    package = lib.mkDefault pkgs.nix;
    inherit (nixSettings) settings registry nixPath;
  };

  home.packages = with pkgs; [
    # gh is installed here rather than via `programs.gh.enable` because the
    # home-manager module manages ~/.config/gh/config.yml as a /nix/store
    # symlink, which then explodes with EROFS when `gh auth login` tries to
    # rewrite the file (e.g. to record git_protocol). Let gh own its config.
    gh
    wget jq eza bat fd ripgrep delta lazygit difftastic micro nodejs_24
    open-browser
    xdg-open
    (writeShellApplication {
      name = "zed";
      text = builtins.readFile ../scripts/zed.sh;
    })
  ];

  xdg.configFile."starship.toml".source = ../config/starship.toml;
  xdg.configFile."lazygit/config.yml".source = ../config/lazygit/config.yml;

  # programs.git renders ~/.config/git/config into the store, but `git config
  # --global` -- what `git lfs install`, `gh auth setup-git` and git's own
  # safe.directory advice all run -- writes to git's global config file, and
  # with no ~/.gitconfig present git picks the XDG path and then cannot take
  # its lock inside /nix/store ("could not lock config file ...: Read-only file
  # system"). Git reads both files, so an empty ~/.gitconfig moves the write
  # target off the symlink without hiding anything: the store file still
  # supplies everything programs.git sets, and a key written here overrides it,
  # visible in `git config --list --show-origin`.
  home.activation.gitconfigSeed = lib.hm.dag.entryAfter ["writeBoundary"] ''
    [ -e "$HOME/.gitconfig" ] || install -m 0644 /dev/null "$HOME/.gitconfig"
  '';

  home.sessionVariables = {
    COLORTERM = "truecolor";
    MANPAGER = "sh -c 'col -bx | bat -l man -p'";
  };

  # Interactive shells only: Rex sets its own BROWSER for the programs it
  # starts directly. Before the login flows, which open GitHub's login page.
  programs.zsh.initContent = lib.mkBefore ''
    export BROWSER=open-browser
  '';

  programs.starship.enable = true;
  programs.fzf.enable = true;
  programs.zoxide.enable = true;
  programs.yazi = {
    enable = true;
    # Changes the shell's directory to the one yazi was left in.
    shellWrapperName = "yy";
  };

  programs.home-manager.enable = true;

  programs.direnv = {
    enable = true;
    nix-direnv.enable = true;
    # 3.2.0 touches the cache watched by other shells and archives the entire
    # checkout. Use the packaged release once nixpkgs includes both fixes.
    nix-direnv.package = if lib.versionAtLeast pkgs.nix-direnv.version "4.0.0"
      then pkgs.nix-direnv
      else pkgs.nix-direnv.overrideAttrs {
        version = "4.0.0";
        installPhase = "install -m400 -D direnvrc $out/share/nix-direnv/direnvrc";
        src = pkgs.fetchFromGitHub {
          owner = "nix-community";
          repo = "nix-direnv";
          tag = "4.0.0";
          hash = "sha256-ERJUdGOXMI1LWmmEzhENoB98qaOlGB2BgHo/Mzd3/1s=";
        };
      };
  };

  programs.git = {
    enable = true;
    settings = {
      core.fsync = "committed";
      core.pager = "delta";
      interactive.diffFilter = "delta --color-only";
      delta = {
        navigate = true;
        side-by-side = true;
        line-numbers = true;
      };
      merge.conflictstyle = "diff3";
      diff.colorMoved = "default";
      difftool.difftastic.cmd = ''difft "$LOCAL" "$REMOTE"'';
      difftool.prompt = false;
      alias = {
        dft = "difftool -t difftastic";
        st = "status";
        co = "checkout";
        br = "branch";
        ci = "commit";
        lg = "log --graph --pretty=format:'%Cred%h%Creset -%C(yellow)%d%Creset %s %Cgreen(%cr) %C(bold blue)<%an>%Creset' --abbrev-commit";
      };
    };
  };
}
