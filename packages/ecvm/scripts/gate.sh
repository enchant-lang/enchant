#!/usr/bin/env bash
# work serve ecvm --http auto --access private -- packages/ecvm/scripts/gate.sh
set -euo pipefail
cd "$(dirname "$0")/../src"
exec ../../../bin/ec run ecvm/control/gate.ec
