{
  description = "Thomnix WSL2";

  nixConfig = {
    extra-substituters = [ "https://cache.numtide.com" ];
    extra-trusted-public-keys = [ "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=" ];
  };

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    nixos-wsl.url = "github:nix-community/NixOS-WSL/main";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    llm-agents.url = "github:numtide/llm-agents.nix";
    # Prebuilt binary; nixpkgs only patches it, so share ours.
    rex = {
      url = "https://pkgs.superlogical.com/rex/nix/snapshot.tar.gz";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    dim-unfocused.url = "path:./bespoke/zellij/dim-unfocused";
    mdv = {
      url = "github:WhoSowSee/mdv";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    mdv-previewer = {
      url = "github:WhoSowSee/mdv-previewer.yazi";
      flake = false;
    };
    # Draws mermaid diagrams as text for the yazi markdown preview
    # (scripts/mdv-mermaid.sh). Pinned to a release because the CLI is pre-1.0
    # and still renaming flags. No nixpkgs follows: it is a several-minute Rust
    # build with no binary cache, so let it rebuild only when this tag moves.
    merman.url = "github:Latias94/merman/v0.10.0";
    # Playwright browsers for the BookCreator repos (home/bookcreator.nix). Keep
    # this tag equal to the @playwright/test version they lock. No nixpkgs
    # follows, so the patched browsers rebuild only when this tag moves.
    playwright-web-flake.url = "github:pietdevries94/playwright-web-flake/1.63.0";

    # Agent skills (SKILL.md format, shared by Claude, Codex, Cursor and
    # Antigravity). Add new GitHub-sourced skills here as `flake = false`
    # inputs, then reference them from `home/skills.nix`.
    superpowers = {
      url = "github:obra/superpowers";
      flake = false;
    };
    anthropic-skills = {
      url = "github:anthropics/skills";
      flake = false;
    };
    addy-agent-skills = {
      url = "github:addyosmani/agent-skills";
      flake = false;
    };
  };

  outputs = {
    self,
    nixpkgs,
    nixos-wsl,
    home-manager,
    ...
  } @ inputs: let
    inherit (self) outputs;
  in {
    checks.x86_64-linux.agent-permissions = import ./tests/agent-permissions.nix {
      pkgs = import nixpkgs { system = "x86_64-linux"; config.allowUnfree = true; };
      codex = inputs.llm-agents.packages.x86_64-linux.codex;
      managedFiles = self.nixosConfigurations.thixos.config.environment.etc;
    };
    checks.x86_64-linux.rex-scripts = import ./tests/rex-scripts.nix {
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
    };

    nixosConfigurations = {
      thixos = nixpkgs.lib.nixosSystem {
        specialArgs = {inherit inputs outputs;};
        system = "x86_64-linux";
        modules = [
          nixos-wsl.nixosModules.default
          home-manager.nixosModules.home-manager
          ./nixos/configuration.nix
          {
            system.stateVersion = "25.05";
            wsl.enable = true;
            wsl.defaultUser = "thom";
            wsl.interop.register = true;
          }
        ];
      };
      yoloixos = nixpkgs.lib.nixosSystem {
        specialArgs = {inherit inputs outputs;};
        system = "x86_64-linux";
        modules = [
          nixos-wsl.nixosModules.default
          home-manager.nixosModules.home-manager
          ./nixos/yoloixos.nix
          {
            system.stateVersion = "25.05";
            wsl.enable = true;
            wsl.defaultUser = "agent";
          }
        ];
      };
      seed = nixpkgs.lib.nixosSystem {
        specialArgs = {inherit inputs outputs;};
        system = "x86_64-linux";
        modules = [
          nixos-wsl.nixosModules.default
          home-manager.nixosModules.home-manager
          ./nixos/seed.nix
          {
            system.stateVersion = "25.05";
            wsl.enable = true;
            wsl.defaultUser = "seed";
            wsl.interop.register = true;
          }
        ];
      };
    };
    homeConfigurations = {
      "thom@nix" = home-manager.lib.homeManagerConfiguration {
        pkgs = import nixpkgs {
          system = "x86_64-linux";
          config.allowUnfree = true;
        };
        extraSpecialArgs = { inherit inputs outputs; };
        modules = [
          ./home/home.nix
          {
            home.username = builtins.getEnv "USER";
            home.homeDirectory = builtins.getEnv "HOME";
          }
        ];
      };
      "agent@nix" = home-manager.lib.homeManagerConfiguration {
        pkgs = import nixpkgs {
          system = "x86_64-linux";
          config.allowUnfree = true;
        };
        extraSpecialArgs = { inherit inputs outputs; };
        modules = [
          ./home/agent.nix
          {
            home.username = builtins.getEnv "USER";
            home.homeDirectory = builtins.getEnv "HOME";
          }
        ];
      };
    };
  };
}
