# SDK-family production from an already captured immutable full engine tree.
# The coordinator recipe is fixed; requests supply the engine input and one
# enumerated product, never an expression or a mutable Git checkout.
{ source, product ? "sdk", previous ? null, preparation ? null }:
let
  storeObject = value: builtins.isString value
    && builtins.match "/nix/store/[0-9a-z]{32}-[^/]+" value != null;
  engine = builtins.storePath source;
  lock = builtins.fromJSON (builtins.readFile (engine + "/flake.lock"));
  pkgs = import (builtins.fetchTree lock.nodes.nixpkgs.locked).outPath { system = "x86_64-linux"; };
  beam = import (engine + "/nix/beam.nix") {
    inherit pkgs;
    otp-src = (builtins.fetchTree lock.nodes.otp-src.locked).outPath;
    elixir-src = (builtins.fetchTree lock.nodes.elixir-src.locked).outPath;
  };
  products = import (engine + "/nix/bl-drop.nix") {
    previousPreparation = if preparation == null then null else builtins.storePath preparation;
    previousSdk = if previous == null then null else builtins.storePath previous;
    inherit pkgs;
    rustPkgs = pkgs;
    inherit (beam) erlang elixir;
    includeDesktop = builtins.pathExists (engine + "/packages/ui/native/wry_webview/Cargo.toml");
  };
in
assert storeObject source;
assert previous == null || storeObject previous;
assert preparation == null || storeObject preparation;
assert builtins.elem product [ "sdk" "compiler" "dependencies" "bl-drop" "coordinator" ];
products.${product}
