# Nix settings shared by the NixOS hosts (nixos/common.nix) and both Home
# Manager profiles (home/base.nix). flake.nix's nixConfig restates the cache,
# because a flake's nixConfig must be a literal.
{ lib, inputs }: let
  flakeInputs = lib.filterAttrs (_: lib.isType "flake") inputs;
in {
  settings = {
    experimental-features = [ "nix-command" "flakes" ];
    flake-registry = "";
    extra-substituters = [ "https://cache.numtide.com" ];
    extra-trusted-public-keys = [ "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=" ];
  };
  registry = lib.mapAttrs (_: flake: { inherit flake; }) flakeInputs;
  nixPath = lib.mapAttrsToList (n: _: "${n}=flake:${n}") flakeInputs;
}
