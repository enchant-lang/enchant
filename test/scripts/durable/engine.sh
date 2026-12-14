#!/usr/bin/env bash
# Headless portion only. The device and browser gates run in qualify.sh.
set -euo pipefail
shopt -s extglob
./bin/ec test \
  test/bl/connector/{keep,graph}_test.bl \
  test/ec/compiler/pure_verify*_test.ec test/ec/api/*.ec \
  test/ec/datom/!(targets_test).ec \
  test/bl/datom/{binary_codec,counter_recovery,file,codec,value_codec,value_validator,key_format_admission,identity_v1_compatibility}_test.bl \
  test/bl/datom/{attr_marks,auto_perf_invariants,valid_time,wrapper_capability}_test.bl \
  test/bl/datom/{concurrency,projection,projection_identity,reconcile}_test.bl \
  test/bl/datom/{current_values,current_reverse,replica_apply,schema_noop,tuple_attrs,txfn,txfn_bounds,txops,txmeta}_test.bl \
  test/ec/data/*.ec \
  test/bl/credential_test.bl \
  test/bl/credential/*.bl \
  test/bl/connector/transport_test.bl \
  test/bl/proc/owned_table_test.bl \
  test/ec/compat/harness_test.ec
python3 test/scripts/durable/integer_oracle.py
python3 test/scripts/durable/directory.py
python3 test/scripts/durable/restore.py
python3 research/connected-datom-consistency/replay.py
python3 test/scripts/durable/consent.py
python3 test/scripts/durable/relay.py
python3 test/scripts/durable/relay_limits.py
python3 test/scripts/durable/attribute_peer.py
python3 test/scripts/durable/partition.py
python3 test/scripts/durable/rolling.py
./bin/ec run examples/datom-live/tour.ec
python3 test/scripts/durable/crash.py
python3 test/scripts/durable/io_errors.py
if [[ ${SPARSE:-1} == 1 ]]; then python3 test/scripts/durable/sparse.py; fi
TMPDIR="${SCALE_ROOT:-${TMPDIR:-/tmp}}" MIB="${MIB:-32}" ./bin/ec run test/scripts/durable/scale.ec
