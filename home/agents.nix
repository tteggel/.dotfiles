# The coding agents, their MCP servers, permissions, skills and settings,
# shared by the personal (home/home.nix) and sandbox (home/agent.nix) profiles.
{ config, pkgs, lib, inputs, ... }: let
  inherit (config.agents) extraInputs;
  llm-agents = inputs.llm-agents.packages.x86_64-linux;
  mcp = import ./mcp.nix {
    inherit pkgs lib;
    enableChrome = config.agents.desktopTools;
  };
  agentDirenv = import ./agent-direnv.nix { inherit pkgs; };
  agentPermissions = import ./agent-permissions.nix { inherit lib; };
  work = import ./work.nix { inherit pkgs lib; };
  claude-cfg = import ./claude.nix {
    inherit pkgs lib extraInputs mcp agentDirenv agentPermissions work;
    inherit (llm-agents) claude-code;
  };
  codex-cfg = import ./codex.nix {
    inherit pkgs lib extraInputs mcp agentDirenv;
    inherit (llm-agents) codex;
  };
  cursor-cfg = import ./cursor.nix {
    inherit pkgs lib extraInputs mcp agentPermissions work;
    # Grok 2 also ships a cursor-agent launcher. Keep work on Cursor's CLI.
    cursor-agent = pkgs.cursor-cli;
  };
  grok-cfg = import ./grok.nix {
    inherit pkgs lib extraInputs;
    inherit (llm-agents) grok;
    inherit (mcp) servers;
  };
  agy = pkgs.writeShellApplication {
    name = "agy";
    runtimeInputs = [ llm-agents.antigravity-cli ] ++ extraInputs;
    # Agents get bash, not the login shell (home/shell.nix).
    text = ''
      export SHELL=${pkgs.bashInteractive}/bin/bash
      exec agy "$@"
    '';
  };
  # llm-agents builds only cmd/entire, but upstream releases also ship
  # git-remote-entire, the git remote helper for entire:// URLs.
  entire = llm-agents.entire.overrideAttrs (old: {
    subPackages = old.subPackages ++ [ "./cmd/git-remote-entire" ];
  });
in {
  imports = [ ./skills.nix ];

  options.agents.desktopTools = lib.mkEnableOption "Windows Chrome integration and document skills";

  options.agents.extraInputs = lib.mkOption {
    type = lib.types.listOf lib.types.package;
    default = [ ];
    description = "Packages on the PATH of every agent, such as the tools the document skills run.";
  };

  config = {
    home.packages = [
      # Picks the personal or work login by directory; see home/claude.nix.
      claude-cfg.wrapper
      codex-cfg.wrapper
      # Work repositories only; see home/cursor.nix.
      cursor-cfg.wrapper
      grok-cfg.wrapper
      agy
      # Keep Entire on the same update cadence as the agent CLIs.
      entire
      (import ./entire-plugins.nix { inherit pkgs lib; })
      (pkgs.writeShellApplication {
        name = "claude-statusline";
        runtimeInputs = [ pkgs.jq pkgs.git ];
        text = builtins.readFile ../scripts/claude-statusline.sh;
      })
    ];

    # `entire login` defaults to the OS keyring via the D-Bus Secret Service.
    # WSL has a session bus but nothing provides org.freedesktop.secrets, so
    # the token write fails ("The name is not activatable") and the login is
    # thrown away. Persist to ~/.config/entire/tokens.json (0600) instead. A
    # session variable, so agents' hooks started outside a login shell get it.
    home.sessionVariables.ENTIRE_TOKEN_STORE = "file";

    home.file = mcp.agyExtensionFiles // claude-cfg.files // cursor-cfg.files // {
      ".codex/rules/gcloud-pam.rules".text = agentPermissions.codexRules;
    };

    # Both Claude profiles' settings.json; see home/claude.nix.
    home.activation.claudeSettings = lib.hm.dag.entryAfter ["linkGeneration"] claude-cfg.settingsActivation;

    home.activation.agyPluginImport = lib.hm.dag.entryAfter ["writeBoundary"] ''
      ${agy}/bin/agy plugin import gemini >/dev/null || true
    '';

    home.activation.grokMcpSeed = lib.hm.dag.entryAfter ["writeBoundary"] grok-cfg.mcpSeed;

    home.activation.agySettingsSeed = lib.hm.dag.entryAfter ["writeBoundary"] ''
      settings="$HOME/.gemini/antigravity-cli/settings.json"
      if [ ! -e "$settings" ]; then
        install -d "$(dirname "$settings")"
        install -m 0644 ${pkgs.writeText "agy-settings.json" (builtins.toJSON {
          enableTelemetry = false;
          chromiumSandbox = true;
        })} "$settings"
      fi
    '';

    # Auto-review, PAM denies, no self-update or attribution; see home/cursor.nix.
    home.activation.cursorSettings = lib.hm.dag.entryAfter ["writeBoundary"] cursor-cfg.settingsSeed;
  };
}
