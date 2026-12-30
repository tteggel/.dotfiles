{ config, pkgs, inputs, lib, ... }: let
  mdv = inputs.mdv.packages.${pkgs.stdenv.hostPlatform.system}.default;
  merman = inputs.merman.packages.${pkgs.stdenv.hostPlatform.system}.default;
  work = import ./work.nix { inherit pkgs lib; };
  docTools = import ./doc-tools.nix { inherit pkgs; };
  # nixpkgs.linear is the macOS desktop app; llm-agents does not package the
  # CLI yet. Pin the upstream Linux binary until it has a maintained Nix package.
  linear-cli = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "linear-cli";
    version = "4.3.1";
    src = pkgs.fetchurl {
      url = "https://github.com/schpet/linear-cli/releases/download/v${finalAttrs.version}/linear-x86_64-unknown-linux-gnu.tar.xz";
      hash = "sha256-9unHN+FpYs9qew0tVeSJ6rKMyN7rPYsiGvPmRpOpxs8=";
    };
    nativeBuildInputs = [ pkgs.autoPatchelfHook pkgs.makeWrapper pkgs.installShellFiles ];
    buildInputs = [ pkgs.stdenv.cc.cc.lib ];
    dontBuild = true;
    installPhase = ''
      runHook preInstall
      install -Dm755 linear "$out/bin/linear"
      install -Dm644 LICENSE "$out/share/licenses/linear-cli/LICENSE"
      install -Dm644 THIRD_PARTY_LICENSES.md "$out/share/licenses/linear-cli/THIRD_PARTY_LICENSES.md"
      runHook postInstall
    '';
    postFixup = ''
      # Patch the ELF interpreter before running the binary for completions.
      autoPatchelf "$out/bin/linear"
      installShellCompletion --cmd linear \
        --bash <("$out/bin/linear" completions bash) \
        --zsh <("$out/bin/linear" completions zsh) \
        --fish <("$out/bin/linear" completions fish)
      wrapProgram "$out/bin/linear" --suffix PATH : ${lib.makeBinPath [ pkgs.libsecret ]}
    '';
    meta = {
      description = "Command-line interface for the Linear issue tracker";
      homepage = "https://github.com/schpet/linear-cli";
      license = lib.licenses.isc;
      mainProgram = "linear";
      platforms = [ "x86_64-linux" ];
      sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    };
  });
  # mdv that draws ```mermaid fences as diagrams, for yazi's markdown preview.
  mdv-mermaid = pkgs.writeShellApplication {
    name = "mdv";
    runtimeInputs = [ mdv merman pkgs.jq ];
    text = builtins.readFile ../scripts/mdv-mermaid.sh;
  };
  googleCloudSdkWithGke = import ./google-cloud-sdk.nix { inherit pkgs; };
  # Consomme's localhost relay cannot forward Node's default dual-stack [::]
  # listener to Windows (microsoft/WSL#41860). Firebase's OAuth callback uses
  # exactly that binding; IPv4 loopback preserves the normal browser login.
  # portfinder also probes the port by binding and instantly closing it on every
  # address. The relay keeps a phantom listener for each probe for about a
  # minute, and a later bind of a different IPv4 address on that port is
  # silently moved to a random port, so the redirect to localhost:9005 finds
  # nothing. Probing only 127.0.0.1 keeps the probe and the listener identical.
  # The login page opens through the `open` package, which ignores $BROWSER
  # and on WSL runs cmd.exe, which is not on PATH here, so it never opened by
  # itself. With $BROWSER set it goes there instead: rex-open in Rex panes,
  # Chrome's bookcreator.dev profile from gcloud-reauth.
  firebase-tools = pkgs.firebase-tools.overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      substituteInPlace "$out/lib/node_modules/firebase-tools/lib/auth.js" \
        --replace-fail 'opn(url).catch(' \
                       '(process.env.BROWSER ? new Promise((resolve, reject) => { const child = require("child_process").spawn(process.env.BROWSER, [url], { stdio: "ignore", detached: true }); child.once("error", reject); child.once("spawn", resolve); child.unref(); }) : opn(url)).catch(' \
        --replace-fail 'server.listen(port, () => {' \
                       'server.listen(port, "127.0.0.1", () => {' \
        --replace-fail 'const getPort = portfinder.getPortPromise;' \
                       'const getPort = async () => { const hosts = portfinder._defaultHosts; portfinder._defaultHosts = ["127.0.0.1"]; try { return await portfinder.getPortPromise(); } finally { portfinder._defaultHosts = hosts; } };'
    '';
  });
  expectedDotfiles = [
    ".ssh" ".cache" ".local" ".config" ".agents" ".claude" ".claude-personal" ".claude-work" ".cursor" ".gemini" ".grok"
    ".zshrc" ".zshenv" ".zprofile" ".zsh_history" ".zcompdump*" ".zsh_sessions"
    ".zoxide.db" ".zoxide.db.zo" ".sudo_as_admin_successful"
    ".init-gh-completed" ".wget-hsts" "src"
    ".nix-profile" ".nix-defexpr" ".nix-channels"
    ".bashrc" ".bash_profile" ".bash_logout" ".bash_history" ".profile"
  ];
  chromeShortcut = "AppData/Local/chrome-devtools-mcp/install-shortcut.ps1";
  windowsProfile = import ./windows-profile.nix { inherit pkgs; };
  # FancyZones lives on the Windows side (PowerToys).
  fancyzones = "AppData/Local/Microsoft/PowerToys/FancyZones";
  # Paths relative to the current Windows user's profile.
  windowsFiles = {
    # Not gated on LocalState existing: WT creates it on its first launch, and
    # on a freshly imaged box wsl is often opened from cmd.exe before WT is.
    "AppData/Local/Packages/Microsoft.WindowsTerminal_8wekyb3d8bbwe/LocalState/settings.json" =
      ../config/windows-terminal.json;
    ".wslconfig" = ../config/wslconfig;
    # The diagnostic/recovery tool stays on Windows so it remains available
    # when WSL cannot start or its network backend is stuck.
    "AppData/Local/wsl-network/wsl-network.ps1" = ../config/windows/wsl-network.ps1;
    ${chromeShortcut} = ../config/windows/install-chrome-devtools-shortcut.ps1;
  } // lib.genAttrs' [
    "settings.json" "custom-layouts.json" "default-layouts.json"
    "layout-hotkeys.json" "layout-templates.json"
  ] (f: lib.nameValuePair "${fancyzones}/${f}" (../config/windows/fancyzones + "/${f}"));
  isMinimal = builtins.getEnv "MINIMAL_ENV" != "";
in {
  imports = [ ./base.nix ] ++ lib.optionals (!isMinimal) [
    ./agents.nix
    # The doc tools serve the document skills (home/skills.nix).
    {
      agents.desktopTools = true;
      agents.extraInputs = docTools.tools;
    }
    ./bookcreator.nix
    ./rex.nix
  ];

  home.activation.windowsProfiles = lib.hm.dag.entryAfter ["writeBoundary"] ''
    powershell=/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe
    fancyzones_src=${../config/windows/fancyzones}
    jq=${pkgs.jq}/bin/jq
    if user_dir=$(${lib.getExe windowsProfile}) && [ -w "$user_dir" ]; then
      ${lib.concatStrings (lib.mapAttrsToList (path: source: ''
        install -D -m 0644 ${source} "$user_dir/${path}"
      '') windowsFiles)}
      if [ -x "$powershell" ]; then
        "$powershell" -NoProfile -ExecutionPolicy Bypass -File \
          "$(/sbin/wslpath -w "$user_dir/${chromeShortcut}")" || true
      fi

      # applied-layouts.json is keyed by GPU-specific monitor-instance IDs, so a
      # blind overwrite would miss displays on another machine. Stamp the default
      # custom grid onto every device the target already knows; fall back to a
      # straight copy when PowerToys has not created the file yet.
      dest="$user_dir/${fancyzones}/applied-layouts.json"
      src="$fancyzones_src/applied-layouts.json"
      if [ -f "$dest" ] && "$jq" -e '."applied-layouts" | type == "array"' "$dest" >/dev/null 2>&1; then
        "$jq" --slurpfile defaults "$fancyzones_src/default-layouts.json" '
          ($defaults[0]."default-layouts"[0].layout) as $layout
          | ."applied-layouts" |= map(. + {"applied-layout": $layout})
        ' "$dest" > "$dest.tmp" && mv "$dest.tmp" "$dest"
        chmod 0644 "$dest"
      else
        install -m 0644 "$src" "$dest"
      fi
      pt_settings="$user_dir/AppData/Local/Microsoft/PowerToys/settings.json"
      if [ -f "$pt_settings" ] && [ -w "$pt_settings" ]; then
        "$jq" '.enabled.FancyZones = true' "$pt_settings" > "$pt_settings.tmp" \
          && mv "$pt_settings.tmp" "$pt_settings"
        chmod 0644 "$pt_settings"
      fi
    fi
  '';

  home.packages = with pkgs; [
    # Rex invokes this directly from its service PATH, outside shell wrappers.
    work.workDir
    linear-cli
    kubectl firebase-tools
    # nixpkgs has no client-only package: this is ClickHouse's single
    # multi-call binary (`clickhouse client`, `clickhouse-client`, `clickhouse
    # local`, ...). It is in the binary cache, so it never builds from source.
    clickhouse
    googleCloudSdkWithGke
    (writeShellApplication {
      name = "gcloud-reauth";
      runtimeInputs = [ 
        googleCloudSdkWithGke
        firebase-tools
      ];
      text = builtins.readFile ../scripts/gcloud-reauth.sh;
    })
    (writeShellApplication {
      name = "gcloud-switch";
      runtimeInputs = [ googleCloudSdkWithGke kubectl fzf ];
      text = builtins.readFile ../scripts/gcloud-switch.sh;
    })
    (writeShellApplication {
      name = "gcloud-iap-ssh";
      runtimeInputs = [ googleCloudSdkWithGke fzf ];
      text = builtins.readFile ../scripts/gcloud-iap-ssh.sh;
    })
    (writeShellApplication {
      name = "hygiene-inspection";
      runtimeInputs = [
        fd git gh
        googleCloudSdkWithGke
        kubectl
      ];
      text = builtins.readFile ../scripts/hygiene-inspection.sh;
    })
    (writeShellApplication {
      name = "init-gh";
      runtimeInputs = [ gh git ];
      text = builtins.readFile ../scripts/init-gh.sh;
    })
    (writeShellApplication {
      name = "wsl-spawn";
      runtimeInputs = [ curl coreutils gnugrep gh windowsProfile ];
      text = builtins.readFile ../scripts/wsl-spawn.sh;
    })
  ] ++ lib.optionals (!isMinimal) ([
    # GUI, so it needs WSLg working — see nixos/wslg.nix for the
    # /mnt/shared_memory mount without which its window renders blank.
    obsidian
  ] ++ docTools.fonts);

  # Lets fontconfig, and so LibreOffice, find docTools.fonts in the profile.
  fonts.fontconfig.enable = !isMinimal;

  xdg.configFile."hygiene-expected-dotfiles".text = builtins.concatStringsSep "\n" expectedDotfiles + "\n";

  programs.yazi = {
    extraPackages = [ mdv-mermaid ];
    plugins.mdv-previewer = inputs.mdv-previewer;
    # Keep the parent and current columns narrow so the preview gets most of the width.
    settings.mgr.ratio = [ 1 1 4 ];
    settings.plugin = {
      prepend_previewers = [
        { url = "*.{md,markdown,txt}"; run = "mdv-previewer"; }
      ];
      prepend_preloaders = [
        { url = "*.{md,markdown,txt}"; run = "mdv-previewer"; }
      ];
    };
  };

  # A kubectl started by an agent outside a login shell needs this as well.
  home.sessionVariables.USE_GKE_GCLOUD_AUTH_PLUGIN = "True";

  # Tested here rather than in init-gh, so a finished init costs no process.
  programs.zsh.initContent = ''
    [ -d "$HOME/.init-gh-completed" ] || init-gh
    printf '\033[1;34m\n%s\033[0m\n' ${lib.escapeShellArg ''
       _   _     _
      | |_| |__ (_)_  _____  ___
      | __| '_ \| \ \/ / _ \/ __|
      | |_| | | | |>  < (_) \__ \
       \__|_| |_|_/_/\_\___/|___/
    ''}
  '';

  # ssh-agent as a systemd user unit, socket at $XDG_RUNTIME_DIR/ssh-agent.
  # The module exports SSH_AUTH_SOCK from the generated shell startup files
  # (skipped when SSH_CONNECTION shows a forwarded agent), so every shell
  # shares the one agent; lingering keeps it up across logins.
  services.ssh-agent.enable = true;

  # The local build cache lives in the user's Podman store. Nix sets
  # SOURCE_DATE_EPOCH, so even a fresh image can look decades old.
  systemd.user.services.podman-image-prune = {
    Unit.Description = "Prune dangling rootless Podman images";
    Service = {
      Type = "oneshot";
      ExecStart = "${lib.getExe pkgs.podman} image prune --force";
    };
  };
  systemd.user.timers.podman-image-prune = {
    Unit.Description = "Prune dangling rootless Podman images weekly";
    Timer = {
      OnCalendar = "weekly";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # AddKeysToAgent, or the agent sits empty until an `ssh-add` by hand: the
  # first ssh/git op that unlocks a key parks it in the agent for the rest of
  # the boot. enableDefaultConfig = false stops home-manager writing its
  # legacy `Host *` defaults (and a deprecation warning) into ~/.ssh/config.
  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    settings."*".AddKeysToAgent = "yes";
  };

  programs.git = {
    includes = work.gitIncludes "thom@bookcreator.com";
    settings.user = {
      name = "Thom Leggett";
      email = "thom@tteggel.org";
    };
  };
}
