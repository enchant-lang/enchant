#!/usr/bin/env bash
# Run the "Fork the machine" fleet as a service (reads PORT and HOST).
#   work serve ecvm --http auto --access private --memory 3G -- enchant-native/init/ecvm/serve-fleet.sh
set -euo pipefail
cd "$(dirname "$0")/.."
export ECVM_TEMPLATE="${ECVM_TEMPLATE:-$HOME/.cache/ecvm/templates/showcase}"
export ECVM_POOL="${ECVM_POOL:-16}"
exec ../target/release/enchant-native run ecvm-fleet.ec
