# Use nix build -j0 -L .#datom-qualification to require a remote builder.
# Keep the Chromium and physical GPU probes on a device-equipped host.
{ pkgs, enchant, sparse ? true }:
let
  developer = pkgs.lib.fileset.toSource {
    root = ../.;
    fileset = pkgs.lib.fileset.unions [
      ../env.ec ../packages ../runtime/bootstrap ../apps/editor/src
    ];
  };
  tests = pkgs.lib.fileset.toSource {
    root = ../.;
    fileset = pkgs.lib.fileset.unions [
      ../bin/ec ../tests/scripts/durable ../scripts/datom-relay ../examples/datom-live
      ../tests/ec/compiler/pure_verify_admission_test.ec
      ../tests/ec/compiler/pure_verify_contracts_and_models_test.ec
      ../tests/ec/compiler/pure_verify_kernel_and_smt_test.ec
      ../tests/ec/compiler/pure_verify_validator_validation_test.ec
      ../tests/ec/compiler/pure_verify_workspace_and_datom_test.ec
      ../tests/ec/api ../tests/ec/data ../tests/ec/datom ../tests/ec/compat/harness_test.ec
      ../tests/bl/datom ../tests/bl/credential_test.bl ../tests/bl/credential
      ../tests/bl/connector ../tests/bl/proc/owned_table_test.bl ../tests/fixtures/datom
      ../research/connected-datom-consistency/replay.py
    ];
  };
in pkgs.runCommand (if sparse then "datom-qualification" else "datom-live") {
  nativeBuildInputs = [ pkgs.python3 pkgs.strace pkgs.openssl ];
  passthru.runtime = enchant;
} ''
  set -eo pipefail
  export HOME="$TMPDIR" ENCHANT_NATIVE_BIN=${enchant}/bin/enchant-native
  mkdir checkout "$out"
  cd checkout
  cp -r ${enchant}/share/enchant-native/. ${tests}/. .
  chmod -R u+w .
  patchShebangs bin/ec
  echo "$ENCHANT_NATIVE_BIN" > "$out/runtime"
  ./bin/ec --version
  ./bin/ec run examples/datom-live/lost-reply.ec | tee "$out/report"
  ./bin/ec run examples/datom-live/sealed-wal.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/group-commit.ec | tee -a "$out/report"
  # Keep optional developer libraries out of the installed runtime checks.
  export DATOM_CHECKOUT="$TMPDIR/developer"
  mkdir "$DATOM_CHECKOUT"
  cp -r ${developer}/. bin tests "$DATOM_CHECKOUT/"
  SPARSE=${if sparse then "1" else "0"} MIB=1024 bash tests/scripts/durable/engine.sh | tee -a "$out/report"
  ./bin/ec test tests/bl/connector/{acl,bytes_browse,clock,console,directory}_test.bl | tee -a "$out/report"
  ./bin/ec run examples/datom-live/feed-overlap.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/feed-crash.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/disk-loss.ec | tee -a "$out/report"
  for control in 1 0 0 1 1 0; do
    DATOM_GATEWAY_CONTROL="$control" ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  done
  DATOM_GATEWAY_CONTROL=1 DATOM_GATEWAY_FAIL=stall ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  DATOM_GATEWAY_FAIL=stall ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  DATOM_GATEWAY_FAIL=1 ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  DATOM_GATEWAY_FAIL=move ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  DATOM_GATEWAY_FAIL=revoke ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  DATOM_GATEWAY_FAIL=recover-grant ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/supervised.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/recover-counts.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/count-window.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/quorum-counts.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/partitioned-desk.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/count-product.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/cross-desk.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/shard-count.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/shared-desk.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/quorum-retention.ec | tee -a "$out/report"
  DATOM_GATEWAY_FAIL=approved ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  DATOM_GATEWAY_FAIL=slow ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  DATOM_GATEWAY_UNCONFIRMED=1 DATOM_GATEWAY_FAIL=1 ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/readers.ec | tee -a "$out/report"
  DATOM_ROUNDS=32 ./bin/ec run examples/datom-live/maintenance.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/online-maintenance.ec | tee -a "$out/report"
  ./bin/ec run examples/datom-live/budget.ec | tee -a "$out/report"
  DATOM_BACKLOG=32 ./bin/ec run examples/datom-live/two-offices.ec | tee -a "$out/report"
  DATOM_REPAIR=fixed DATOM_ROUNDS=64 ./bin/ec run examples/datom-live/sustained.ec | tee -a "$out/report"
  DATOM_REPAIR=wide DATOM_ROUNDS=64 ./bin/ec run examples/datom-live/sustained.ec | tee -a "$out/report"
  DATOM_QUEUED_RETRY=1 DATOM_ROUNDS=64 ./bin/ec run examples/datom-live/sustained.ec | tee -a "$out/report"
  DATOM_ROUNDS=64 ./bin/ec run examples/datom-live/sustained.ec | tee -a "$out/report"
  DATOM_QUEUED_RETRY=1 DATOM_TIMINGS=1 DATOM_ROUNDS=64 ./bin/ec run examples/datom-live/sustained.ec | tee -a "$out/report"
  DATOM_TIMINGS=1 DATOM_ROUNDS=64 ./bin/ec run examples/datom-live/sustained.ec | tee -a "$out/report"
  ${pkgs.lib.optionalString sparse "python3 tests/scripts/durable/large_directory.py | tee -a \"$out/report\""}
''
