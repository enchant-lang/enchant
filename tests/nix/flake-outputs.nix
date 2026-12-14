# Run with nix eval --impure --file tests/nix/flake-outputs.nix
# Evaluate on any host without attempting to build foreign binaries.
let
  flake = builtins.getFlake (toString ../..);
  release = builtins.fromJSON (builtins.readFile ../../nix/release.json);
  check = system: linux:
    let
      packages = flake.packages.${system};
      shells = flake.devShells.${system};
      apps = flake.apps.${system};
      checks = flake.checks.${system};
    in
    assert shells.default.system == system;
    assert packages.default.drvPath == packages.enchant.drvPath;
    assert checks.native.drvPath == packages.enchant.drvPath;
    assert checks.kernel.drvPath == packages.kernel.drvPath;
    assert apps.default.program == apps.ec.program;
    assert (packages ? enchant-bin) == (release.binaries ? ${system});
    assert (shells ? connections) == linux;
    assert (packages ? command-executor) == linux;
    assert (packages ? artifact-platform) == linux;
    assert !linux || (packages.command-executor.system == system && packages.artifact-platform.system == system);
    true;
in
check "x86_64-linux" true && check "aarch64-linux" true && check "aarch64-darwin" false
