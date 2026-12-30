{
  lib,
  pkgs,
  ...
}: {
  imports = [ ./common.nix ];

  wsl.defaultUser = "agent";
  networking.hostName = "yoloixos";

  # NixOS-WSL grants the default user wheel and passwordless sudo. Its
  # binfmt and PATH settings alone do not disable Windows interop.
  security.sudo.enable = false;
  nix.settings.trusted-users = lib.mkForce [ "root" ];
  wsl.wslConf = {
    automount.enabled = lib.mkForce false;
    interop.enabled = false;
    interop.appendWindowsPath = false;
  };
  wsl.interop.register = lib.mkForce false;
  wsl.interop.includePath = false;

  users.users = {
    agent = {
      isNormalUser = true;
      extraGroups = lib.mkForce [ ];
      shell = pkgs.zsh;
      linger = true;
    };
  };

  systemd.slices."user-1000" = {
    description = "User 1000 (agent) slice";
    sliceConfig = {
      MemoryMax = "4G";
      CPUQuota = "200%";
      TasksMax = 1024;
      # WSL shares networking across distros. Scope filtering to the agent's
      # slice, and allow the default WSL DNS tunnel through the private range.
      IPAddressDeny = [
        "localhost"
        "link-local"
        "10.0.0.0/8"
        "100.64.0.0/10"
        "172.16.0.0/12"
        "192.168.0.0/16"
        "fc00::/7"
      ];
      IPAddressAllow = "10.255.255.254";
    };
  };

  home-manager.users.agent = import ../home/agent.nix;
}
