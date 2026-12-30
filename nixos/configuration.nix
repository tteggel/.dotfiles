{
  pkgs,
  ...
}: {
  imports = [ ./common.nix ./embedded.nix ./wslg.nix ];

  # NixOS-WSL already trusts its default user when sudo is passwordless.
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };

  # Direnv copies a repository into the store each time its flake shell reloads
  # with changed files, which piles up without this. The timer is persistent, so
  # a run missed while WSL was down happens at the next start. System
  # generations older than 30 days go too, since each keeps its packages alive;
  # the current one always stays.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 30d";
  };

  wsl.defaultUser = "thom";
  networking.hostName = "thixos";

  # BookCreator's local dev apps must run on these origins (CORS), but public
  # DNS points them at Fastly. Node dev servers bind IPv4 through the preload
  # in home/shell.nix, so 127.0.0.1 is what answers. ::1 stays for servers that
  # still listen on [::], which the shared localhost refuses over 127.0.0.1
  # (see common.nix): clients try 127.0.0.1 first, then fall back to ::1.
  networking.hosts = let
    names = [
      "app-local.dev.bookcreator.com"
      "admin-local.dev.bookcreator.com"
      "read-local.dev.bookcreator.com"
      "missioncontrol-local.dev.bookcreator.com"
      "diagnostics-local.dev.bookcreator.com"
    ];
  in {
    "127.0.0.1" = names;
    "::1" = names;
  };

  users.users = {
    thom = {
      isNormalUser = true;
      shell = pkgs.zsh;
      linger = true;
    };
  };

  home-manager.users.thom = import ../home/home.nix;

  services.tailscale.enable = true;
}
