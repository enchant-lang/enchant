#!/usr/bin/env bash
# Headless portion only. The device and browser gates run in qualify.sh.
set -euo pipefail
shopt -s extglob
# The queue integration uses proc.reconcile from the developer checkout.
identity=tests/bl/datom/projection_identity_test.bl
(cd "${DATOM_CHECKOUT:-.}" && ./bin/ec test "$identity")
./bin/ec test \
  tests/bl/connector/{keep,graph}_test.bl \
  tests/ec/compiler/pure_verify*_test.ec tests/ec/api/*.ec \
  tests/ec/datom/!(targets_test).ec \
  tests/bl/datom/{binary_codec,counter_recovery,file,codec,value_codec,value_validator,key_format_admission,identity_v1_compatibility}_test.bl \
  tests/bl/datom/{attr_marks,auto_perf_invariants,valid_time,wrapper_capability}_test.bl \
  tests/bl/datom/{concurrency,projection,reconcile}_test.bl \
  tests/bl/datom/{current_values,current_reverse,replica_apply,schema_noop,tuple_attrs,txfn,txfn_bounds,txops,txmeta}_test.bl \
  tests/ec/data/*.ec \
  tests/bl/credential_test.bl \
  tests/bl/credential/*.bl \
  tests/bl/connector/transport_test.bl \
  tests/bl/proc/owned_table_test.bl \
  tests/ec/compat/harness_test.ec
python3 tests/scripts/durable/integer_oracle.py
python3 tests/scripts/durable/directory.py
python3 tests/scripts/durable/restore.py
python3 research/connected-datom-consistency/replay.py
python3 tests/scripts/durable/consent.py
python3 tests/scripts/durable/relay.py
python3 tests/scripts/durable/relay_limits.py
python3 tests/scripts/durable/attribute_peer.py
python3 tests/scripts/durable/partition.py
python3 tests/scripts/durable/rolling.py
./bin/ec run examples/datom-live/tour.ec
python3 tests/scripts/durable/crash.py
python3 tests/scripts/durable/io_errors.py
if [[ ${SPARSE:-1} == 1 ]]; then python3 tests/scripts/durable/sparse.py; fi
TMPDIR="${SCALE_ROOT:-${TMPDIR:-/tmp}}" MIB="${MIB:-32}" ./bin/ec run tests/scripts/durable/scale.ec
