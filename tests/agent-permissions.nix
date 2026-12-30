{ pkgs, codex, managedFiles, sandbox }: let
  policy = import ../home/agent-permissions.nix { inherit (pkgs) lib; };
  sdk = import ../home/google-cloud-sdk.nix { inherit pkgs; };
  agent = sandbox.users.users.agent;
  wsl = sandbox.wsl.wslConf;
  fixture = pkgs.writeText "agent-permissions.json" (builtins.toJSON {
    inherit policy;
    managedFiles = builtins.mapAttrs (_: file: {
      inherit (file) text mode user group;
    }) (pkgs.lib.filterAttrs (name: _: builtins.elem name [
      "codex/requirements.toml"
      "claude-code/managed-settings.json"
    ]) managedFiles);
  });
in
# Check the merged configuration, including defaults from NixOS-WSL.
assert agent.uid == 1000 && agent.extraGroups == [ ];
assert !sandbox.security.sudo.enable && !sandbox.services.openssh.enable;
assert sandbox.nix.settings.trusted-users == [ "root" ];
assert !wsl.automount.enabled && !wsl.interop.enabled && !wsl.interop.appendWindowsPath;
assert !sandbox.wsl.interop.register && !sandbox.wsl.interop.includePath;
assert sandbox.systemd.slices."user-1000".sliceConfig.IPAddressDeny != [ ];
pkgs.runCommand "agent-permissions-check" {
  nativeBuildInputs = [ pkgs.python3 codex ];
} ''
  python3 ${./agent-permissions.py} ${fixture} ${sdk}
  touch "$out"
''
