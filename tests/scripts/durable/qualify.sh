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
SCALE_ROOT="$scale_root" bash tests/scripts/durable/engine.sh
./bin/ec test \
  tests/ec/runtime/{distributed_cluster,distributed_time_travel,self_healing_immune,auto_placement_and_federated_gpu,gpu_daemon_and_sharded_cluster}_test.ec \
  tests/ec/reactive/{live_app_wasm_cutover,local_first_sync,dbsp_and_choreography,unified_image_dbsp_lens,unified_live_cutover}_test.ec \
  tests/ec/datom/targets_test.ec \
  tests/ec/runtime/{gpu_live_dom_and_mpk_daemon,mpk_gpu_zero_copy,table_take}_test.ec
./bin/ec run examples/datom-live/browser.ec
DATOM_COUNTS=1 DATOM_BROWSER_TEST=1 ./bin/ec run examples/datom-live/authorized-work.ec
# Run separately so software fallback is visible even when the suite passes.
targets=$(./bin/ec run tests/ec/datom/targets_test.ec)
echo "$targets"
grep -Fq ':gpu true :verified 4' <<<"$targets"
./bin/ec run research/connected-datom-consistency/veto.ec
