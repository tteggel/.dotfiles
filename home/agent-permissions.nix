{ lib }: let
  # Keep stable and preview commands together in every agent's policy.
  commands = [ "gcloud pam" "gcloud alpha pam" "gcloud beta pam" ];
  tokens = map (lib.splitString " ") commands;
  shellRules = tool: lib.concatMap
    (command: [ "${tool}(${command})" "${tool}(${command} *)" ])
    commands;
in {
  claudeDeny = shellRules "Bash";
  # For Cursor's cli-config.json (home/cursor.nix). A Shell rule matches the
  # command itself and anything that starts with it plus a space, so
  # `gcloud pam` also covers `gcloud pam grants create ...`.
  cursorDeny = map (command: "Shell(${command})") commands;

  # Most restrictive wins, even against a repository's matching allow rule.
  codexRules = lib.concatMapStringsSep "\n" (pattern: ''
    prefix_rule(
        pattern = ${builtins.toJSON pattern},
        decision = "forbidden",
        justification = "Google Cloud PAM commands are disabled on this machine.",
    )
  '') tokens;

  # /etc/codex/requirements.toml is enforced independently of user/repo config.
  codexRequirements = lib.concatMapStringsSep "\n" (pattern: ''
    [[rules.prefix_rules]]
    pattern = [${lib.concatMapStringsSep ", " (token: "{ token = ${builtins.toJSON token} }") pattern}]
    decision = "forbidden"
    justification = "Google Cloud PAM commands are disabled on this machine."
  '') tokens;
}
