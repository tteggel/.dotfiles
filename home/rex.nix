# Rex: the flake's Home Manager module runs the personal server; this adds the
# workspace config, the Windows loader, config reloads on every switch, and
# the handover from the experimental `nix profile` install. README: "Rex on
# Windows with WSL tools".
{ config, pkgs, lib, inputs, ... } @ args: let
  rex = config.services.rex.package;
  windowsProfile = import ./windows-profile.nix { inherit pkgs; };
  wslRexEndpoint = "http://127.0.0.1:7297";
  # Each machine's server joins the tailnet as its own device, named after the
  # machine. NixOS hosts give their hostName; a standalone profile reads it from
  # /etc/hostname (the --impure it needs for USER and HOME also allows this).
  machineName =
    if args ? osConfig
    then args.osConfig.networking.hostName
    else lib.toLower (lib.head (lib.splitString "." (lib.trim (builtins.readFile /etc/hostname))));
  reloadRex = pkgs.writeShellApplication {
    name = "reload-rex";
    runtimeInputs = [ rex pkgs.jq ];
    text = builtins.readFile ../scripts/reload-rex.sh;
  };
in {
  imports = [ inputs.rex.homeManagerModules.default ];

  services.rex = {
    enable = true;
    extraListen = [ wslRexEndpoint ];
    allowAnonymous = true;
    # Rex's built-in Tailscale node, https://rex-<machine>.<tailnet>.ts.net,
    # for phones and other machines. Only the Tailscale account that enrolled
    # it may connect, so sign every server and device in with the same account.
    # The node's identity is saved under its name: renaming re-enrolls it.
    tailscale = {
      enable = true;
      hostname = lib.mkDefault "rex-${machineName}";
    };
    environment.PATH = "${config.home.profileDirectory}/bin:/run/wrappers/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/usr/bin:/bin";
  };
  # The official module keeps a running service alive during switches. Also
  # leave a manually started server alone: scripts/restart-rex.sh hands it
  # over after Rebuild or Update, once nothing else needs that terminal.
  systemd.user.services.rex.Service.ExecCondition = pkgs.writeShellScript "rex-no-existing-server" ''
    ! ${lib.getExe rex} --autostart=false server status >/dev/null 2>&1
  '';

  programs.rex.config = ../config/rex/init.lua;

  # Commands typed in zsh report themselves to Rex, so collapsed tool strips
  # can name, time and flag them without knowing each program.
  programs.zsh.initContent = ''
    source ${../config/rex/command-status.zsh}
  '';

  home.packages = [
    (pkgs.writeShellApplication {
      name = "session-picker";
      runtimeInputs = [ rex pkgs.fzf pkgs.zoxide pkgs.gh pkgs.git ];
      text = builtins.readFile ../scripts/session-picker.sh;
    })
    # Collapsed tool strips run this from config/rex/init.lua, with its own
    # Python, Rex and Git. It is the strip's own program, under the name that
    # init.lua's rex_summary resume rule trusts, so the strip comes back after
    # a server restart. A summary that exits starts again a second later and
    # keeps its strip; closing the strip hangs up both. -P keeps the script's
    # directory, /nix/store, off sys.path: imports would list the whole store,
    # and a strip closed during that slower start would leave its hidden tool
    # running. Each redraw flushes, so Python needs no -u.
    (pkgs.writeShellApplication {
      name = "rex-summary";
      runtimeInputs = [ rex pkgs.git ];
      text = ''
        while :; do
          ${lib.getExe pkgs.python3} -P ${../config/rex/summary.py} "$@" || true
          sleep 1
        done
      '';
    })
  ];

  # The Windows preview reads its palette from its local Rex server. Its Lua
  # loader forwards the shared workspace actions to the active WSL host.
  # config.ini, the Windows app's settings, is owned here too: each switch
  # overwrites changes made in the app's Settings screen.
  home.activation.rexWindows = lib.hm.dag.entryAfter ["writeBoundary"] ''
    if user_dir=$(${lib.getExe windowsProfile}) && [ -w "$user_dir/AppData/Roaming" ]; then
      rex_dir="$user_dir/AppData/Local/Superlogical/Rex"
      if [ -d "$rex_dir" ]; then
        install -D -m 0644 ${pkgs.replaceVars ../config/rex/windows.lua {
          inherit wslRexEndpoint;
          workspace = builtins.readFile ../config/rex/init.lua;
        }} "$user_dir/AppData/Roaming/rex/init.lua"
        if [ -w "$rex_dir" ]; then
          install -m 0644 ${../config/rex/windows-config.ini} "$rex_dir/config.ini"
        fi
      fi
    fi
  '';

  # Remove the experimental profile install only after Home Manager has put
  # the flake-pinned replacement on PATH. The running personal server survives.
  home.activation.rexProfileMigration = lib.hm.dag.entryAfter ["installPackages"] ''
    rex_profiles=$(${pkgs.nix}/bin/nix profile list --json | ${pkgs.jq}/bin/jq -r '
      .elements | to_entries[]
      | select((.value.originalUrl // "") | startswith("https://pkgs.superlogical.com/rex/nix/"))
      | .key')
    if [[ -n "$rex_profiles" ]]; then
      while IFS= read -r rex_profile; do
        run ${pkgs.nix}/bin/nix profile remove "$rex_profile"
      done <<<"$rex_profiles"
    fi
  '';

  # Applies to direct switches as well as the shared rebuild/update workflow.
  # Install both configs and finish profile migration before notifying Rex.
  home.activation.rexReload = lib.hm.dag.entryAfter
    [ "linkGeneration" "installPackages" "rexWindows" "rexProfileMigration" ] ''
      run ${lib.getExe reloadRex}
    '';
}
