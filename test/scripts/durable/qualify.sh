#!/usr/bin/env bash
# From the checkout root with a matching release build. Local synthetic data only.
set -euo pipefail
for program in strace python3 node; do command -v "$program"; done
# Keep socket paths short and clean up per-process fixture directories.
scale_root=${TMPDIR:-/tmp}
scratch=$(mktemp -d /tmp/ec-qual.XXXXXXXX)
trap 'rm -rf -- "$scratch"' EXIT
export TMPDIR="$scratch"
git rev-parse HEAD
./bin/ec --version
./bin/ec test \
  test/bl/connector/{keep,graph}_test.bl \
  test/ec/api/*.ec \
  test/ec/datom/*.ec \
  test/bl/datom/{binary_codec,codec,value_codec,value_validator,key_format_admission,identity_v1_compatibility}_test.bl \
  test/bl/datom/{projection,projection_identity,reconcile}_test.bl \
  test/bl/datom/{current_values,current_reverse,replica_apply,schema_noop,tuple_attrs,txfn,txfn_bounds,txops,txmeta}_test.bl \
  test/ec/data/*.ec \
  test/ec/runtime/{distributed_cluster,distributed_time_travel,self_healing_immune,auto_placement_and_federated_gpu,gpu_daemon_and_sharded_cluster}_test.ec \
  test/ec/reactive/{live_app_wasm_cutover,local_first_sync,dbsp_and_choreography,unified_image_dbsp_lens,unified_live_cutover}_test.ec \
  test/bl/credential_test.bl \
  test/bl/credential/*.bl \
  test/bl/connector/transport_test.bl \
  test/bl/proc/owned_table_test.bl \
  test/ec/compat/harness_test.ec \
  test/ec/runtime/{gpu_live_dom_and_mpk_daemon,mpk_gpu_zero_copy,table_take}_test.ec
python3 test/scripts/durable/integer_oracle.py
python3 research/connected-datom-consistency/replay.py
python3 test/scripts/durable/consent.py
python3 test/scripts/durable/crash.py
python3 test/scripts/durable/sparse.py
# Run separately so software fallback is visible even when the suite passes.
targets=$(./bin/ec run test/ec/datom/targets_test.ec)
echo "$targets"
grep -Fq ':gpu true :verified 4' <<<"$targets"
./bin/ec run research/connected-datom-consistency/veto.ec
TMPDIR="$scale_root" MIB="${MIB:-32}" ./bin/ec run test/scripts/durable/scale.ec
