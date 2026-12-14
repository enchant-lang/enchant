# Remote-only fixture for a trusted pre-cutover SDK. Both engines run
# sequentially on one guest disk. This compares stacks, not isolated LSMs.
{ sdk }:
let
  repo = builtins.getFlake ("git+file://" + toString ../.);
  pkgs = repo.inputs.nixpkgs.legacyPackages.x86_64-linux;
  enchant = repo.packages.x86_64-linux.enchant;
  legacy = builtins.storePath sdk;
  meta = builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.readFile (legacy + "/artifact.json")));
  # Only adapt the old public ABI and the fixed workload parameters.
  adapt = name: pkgs.writeText "${name}.bl" (builtins.replaceStrings
    [ "datom.store.durable" "datom.change.current" " {:layout :paged-ranges}"
      "ec.core.time/monotonic-time" "ec.io.files/rm-rf"
      ''(ec.sys/env "DATOM_TRIALS")'' ''(ec.sys/env "DATOM_COMMITS")''
      ''(ec.sys/env "DATOM_ROWS")'' ''(ec.sys/env "DATOM_FRESH_ONLY")'' ]
    [ "datom.store-fjall" "datom.current" ""
      "erlang/monotonic_time" "File/rm_rf!"
      ''"3"'' ''"128"'' ''"96"'' ''"0"'' ]
    (builtins.readFile (../examples/datom-live + "/${name}.ec")));
  bench = pkgs.writeShellScriptBin "compare-datom" ''
    set -euo pipefail
    umask 077
    root=/var/lib/datom-comparison
    mkdir -p "$root"/{tmp,native/bin,legacy}
    export TMPDIR="$root/tmp" HOME="$root"
    test "$(stat -c %d "$TMPDIR")" = "$(stat -c %d /)"
    findmnt -n -o SOURCE,FSTYPE -T "$TMPDIR"
    cd "$root/native"
    cp -r ${enchant}/share/enchant-native/. .
    cp ${../bin/ec} bin/ec
    cp ${../examples/datom-live/mixed.ec} mixed.ec
    cp ${../examples/datom-live/throughput.ec} throughput.ec
    cp ${../examples/datom-live/tracking-cost.ec} tracking-cost.ec
    cp ${adapt "mixed"} ../legacy/mixed.bl
    cp ${adapt "throughput"} ../legacy/throughput.bl
    export DATOM_TRIALS=3 DATOM_COMMITS=128 DATOM_ROWS=96 DATOM_FRESH_ONLY=0
    export ENCHANT_NATIVE_BIN=${enchant}/bin/enchant-native
    export ERL_FLAGS="+S 1:1 +A 1 +SDcpu 1:1 +SDio 1"
    echo "Native ${enchant} and SDK ${legacy}"
    # Reverse which stack goes first in each workload on the second pass.
    for entry in native/mixed legacy/mixed legacy/throughput native/throughput \
                 legacy/mixed native/mixed native/throughput legacy/throughput; do
      echo "Measuring $entry"
      cd "$root/''${entry%/*}"
      name="''${entry#*/}"
      if [[ $entry = native/* ]]; then
        bash bin/ec run "$name.ec"
      else
        ${legacy}/bin/bl run "$name.bl"
      fi
    done
    # Separate native-only cost of recovering a missed notification.
    cd "$root/native"
    DATOM_TRIALS=6 bash bin/ec run tracking-cost.ec
  '';
in
assert meta.kind == "sdk" && meta.target == "x86_64-linux";
pkgs.testers.runNixOSTest {
  name = "datom-comparison";
  nodes.machine = {
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 3072;
    virtualisation.cores = 1;
    environment.systemPackages = [ bench ];
  };
  testScript = ''
    from datetime import timedelta
    machine.start()
    machine.wait_for_unit("multi-user.target")
    results = machine.succeed("set -o pipefail; compare-datom | tee /tmp/measurements", timeout=timedelta(seconds=900))
    print(results)
    assert results.count(":commits 128") == 24, results
    assert results.count(":median ") == 16, results
    assert results.count(":tracking true ") == results.count(":tracking false ") == 6, results
    machine.copy_from_machine("/tmp/measurements")
  '';
}
