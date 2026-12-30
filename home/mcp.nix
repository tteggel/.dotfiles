{ pkgs, lib, enableChrome ? true }: let
  servers = lib.optionalAttrs enableChrome {
    chrome-devtools = {
      command = "npx";
      args = [
        "-y"
        "chrome-devtools-mcp@1.17.0"
        "--no-usage-statistics"
        "--no-performance-crux"
        "--browser-url=http://127.0.0.1:9222"
      ];
    };
  };

  claudeMcpConfig = pkgs.writeText "mcp.json" (builtins.toJSON {
    mcpServers = lib.mapAttrs (_: srv: { type = "stdio"; } // srv) servers;
  });

  # ~/.cursor/mcp.json (home/cursor.nix).
  cursorMcpConfig = pkgs.writeText "cursor-mcp.json" (builtins.toJSON {
    mcpServers = servers;
  });

  # A JSON array is also a TOML array.
  codexInline = srv:
    "command=${builtins.toJSON srv.command},args=${builtins.toJSON srv.args},startup_timeout_ms=60000";

  # `-c` overrides for home/codex.nix.
  codexConfig = lib.mapAttrsToList (name: srv: "mcp_servers.${name}={${codexInline srv}}") servers;

  agyExtensionFiles = lib.listToAttrs (lib.mapAttrsToList
    (name: srv: lib.nameValuePair
      ".gemini/extensions/${name}/gemini-extension.json"
      { text = builtins.toJSON { inherit name; version = "1.0.0"; mcpServers.${name} = srv; }; })
    servers);
in {
  inherit servers claudeMcpConfig cursorMcpConfig codexConfig agyExtensionFiles;
}
