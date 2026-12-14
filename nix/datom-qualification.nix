# Use nix build -j0 -L .#datom-qualification to require a remote builder.
# Keep the Chromium and physical GPU probes on a device-equipped host.
{ pkgs, enchant, sparse ? true }:
let
  tests = pkgs.lib.fileset.toSource {
    root = ../.;
    fileset = pkgs.lib.fileset.unions [
      ../env.ec ../bin/ec ../test/scripts/durable ../scripts/datom-relay ../examples/datom-live
      ../test/ec/compiler/pure_verify_admission_test.ec
      ../test/ec/compiler/pure_verify_contracts_and_models_test.ec
      ../test/ec/compiler/pure_verify_kernel_and_smt_test.ec
      ../test/ec/compiler/pure_verify_validator_validation_test.ec
      ../test/ec/compiler/pure_verify_workspace_and_datom_test.ec
      ../test/ec/api ../test/ec/data ../test/ec/datom ../test/ec/compat/harness_test.ec
      ../test/bl/datom ../test/bl/credential_test.bl ../test/bl/credential
      ../test/bl/connector ../test/bl/proc/owned_table_test.bl ../test/fixtures/datom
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
  SPARSE=${if sparse then "1" else "0"} MIB=1024 bash test/scripts/durable/engine.sh | tee -a "$out/report"
  ./bin/ec run examples/datom-live/disk-loss.ec | tee -a "$out/report"
  for control in 1 0 0 1 1 0; do
    DATOM_GATEWAY_CONTROL="$control" ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  done
  DATOM_GATEWAY_CONTROL=1 DATOM_GATEWAY_FAIL=stall ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  DATOM_GATEWAY_FAIL=stall ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  DATOM_GATEWAY_FAIL=1 ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
  DATOM_GATEWAY_FAIL=move ./bin/ec run examples/datom-live/gateways.ec | tee -a "$out/report"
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
  ${pkgs.lib.optionalString sparse "python3 test/scripts/durable/large_directory.py | tee -a \"$out/report\""}
''
