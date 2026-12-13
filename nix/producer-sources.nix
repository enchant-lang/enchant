# Separate compilation inputs from the complete deployable SDK payload.
{ lib, root ? ../. }:
let
  source = names: lib.fileset.toSource {
    inherit root;
    fileset = lib.fileset.unions (map (name: root + "/${name}") names);
  };
in {
  dependencies = source ([ "priv/bootstrap/seed" "bl.lock" ] ++ map
    (name: "packages/dev/bootstrap/${name}.bl")
    [ "deps" "deps-compile" "store" "hex" "drop" "release" "claim"
      "app-resource" "substrate" "mix-shim" ]);
  compiler = source [
    "runtime/bootstrap" "priv/host" "packages/compiler/seed" "priv/bootstrap/seed" "packages/dev/bootstrap"
    "runtime/library/multi.ec" "runtime/library/bl/env.ec.org" "runtime/library/bl/util.ec.org"
    "runtime/library/bl/loading-policy.ec" "runtime/library/bl/native-declarations.ec"
    "runtime/library/proc/owner-registry.ec" "runtime/library/vm/native.ec"
    "env.bl" "bl.lock" "bin/bl-producer" "bin/bl-stage-hosts"
    "scripts/qualify-artifact-generation" "scripts/check-source-floor"
    "scripts/assemble-compiler-generations.py" "scripts/check-produced-compiler.py"
    "scripts/compiler-unit-baseline.py"
    "scripts/demo-artifact-production" "scripts/check-execution-history"
    "tests/scripts/artifact-generation.bl"
  ];
}
