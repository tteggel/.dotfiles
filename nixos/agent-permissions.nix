{ lib, ... }: let
  policy = import ../home/agent-permissions.nix { inherit lib; };
  managedFile = text: {
    inherit text;
    mode = "0444";
    user = "root";
    group = "root";
  };
in {
  # https://learn.chatgpt.com/docs/enterprise/managed-configuration
  environment.etc."codex/requirements.toml" = managedFile policy.codexRequirements;

  # https://code.claude.com/docs/en/managed-settings
  environment.etc."claude-code/managed-settings.json" = managedFile (builtins.toJSON {
    permissions = {
      deny = policy.claudeDeny;
      disableBypassPermissionsMode = "disable";
    };
  });

  # Cursor's CLI has no managed permissions file on Linux. Its PAM denies are
  # in the user's cli-config.json (home/cursor.nix), backed by the PAM-less SDK.
}
