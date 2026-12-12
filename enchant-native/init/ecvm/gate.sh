#!/usr/bin/env bash
# work serve ecvm --http auto --access private -- enchant-native/init/ecvm/gate.sh
set -euo pipefail
cd "$(dirname "$0")/.."
exec ../target/release/enchant-native run ecvm/gate.ec
