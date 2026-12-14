{
  system ? builtins.currentSystem,
  pkgs ? let
    lock = builtins.fromJSON (builtins.readFile ./flake.lock);
    locked = lock.nodes.nixpkgs.locked;
    nixpkgs = builtins.fetchTarball {
      url = "https://github.com/${locked.owner}/${locked.repo}/archive/${locked.rev}.tar.gz";
      sha256 = locked.narHash;
    };
  in
  import nixpkgs { inherit system; },
}:
let
  release = builtins.fromJSON (builtins.readFile ./nix/release.json);
  enchant = import ./nix/enchant.nix {
    inherit pkgs;
    root = ./.;
  };
in
{
  default = enchant;
  inherit enchant;
}
// pkgs.lib.optionalAttrs (release.binaries ? ${pkgs.stdenv.hostPlatform.system}) {
  enchant-bin = import ./nix/enchant-bin.nix { inherit pkgs; };
}
