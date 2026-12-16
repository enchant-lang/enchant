#!/usr/bin/env bash
# Exercise the documented project from fresh CLI processes sharing one ledger.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
ec="$root/bin/ec"
project="$(mktemp -d)"
trap 'rm -rf "$project"' EXIT
cd "$project"
mkdir src
echo '{:name "laws" :paths ["src"]}' >env.ec
sed -n '/^#+begin_src enchant$/,/^#+end_src$/{ /^#+/!p; }' \
  "$root/docs/architecture/prove.ec.org" >src/laws.ec
cat >>src/laws.ec <<'LAWS'
(defn swapped [x y] (<= y x))
(defn caller [xs] (restore xs))
(defn bad-rot90 [grid] (= (rot90 (rot90 grid)) grid))
(defn fold-pass [x] (do (+ 1 2) (if true (+ (* 2 3) x) (- x))))
LAWS

check() {
  local code="$1" output status=0
  shift
  output="$("$ec" prove "$@" --json)" || status=$?
  if [[ $status != "$code" ]]; then
    printf 'Unexpected exit %s for %s\n%s\n' "$status" "$*" "$output" >&2
    return 1
  fi
  printf '%s\n' "$output"
}

check 0 laws/restore | grep -F '"cache":"miss"'
check 0 laws/restore | grep -F '"cache":"verified"'
check 0 laws/restore-law | grep -F '"cache":"miss"'
check 0 laws/restore-law | grep -F '"cache":"verified"'
check 1 laws/flip | grep -F '"counterexample":[[1,2]]' | grep -F '"laws/caller"' | grep -F '"cached-dependents":["laws/restore","laws/restore-law"]'
check 0 laws/strength-reduction | grep -F '"method":"polynomial-normalization"' | grep -F '"cache":"miss"'
check 0 laws/strength-reduction | grep -F '"method":"polynomial-normalization"' | grep -F '"cache":"verified"'
check 0 laws/abs-nonneg | grep -F '"method":"polynomial-branch-kernel"' | grep -F '"status":"checked"' | grep -F '"cache":"miss"'
check 1 laws/abs-nonneg --policy none | grep -F '"reason":"axiom"'
check 0 laws/involution | grep -F '"status":"conditional"'
check 0 laws/rect-rot90-4 | grep -F '"method":"polynomial-normalization"'
check 0 laws/fold-pass --pass optimize | grep -F '"scope":"translation-validation"' | grep -F '"changed?":true' | grep -F '"cache":"miss"'
check 0 laws/fold-pass --pass optimize | grep -F '"cache":"verified"'
check 1 laws/fold-pass --pass bogus | grep -F '"status":"unknown"'
check 0 laws/grid-law | grep -F '"method":"dihedral-normalization"' | grep -F '"cache":"miss"'
check 0 laws/grid-law | grep -F '"method":"dihedral-normalization"' | grep -F '"cache":"verified"'
check 0 laws/rot90-order-4 | grep -F '"scope":"grid-symmetry"'
check 1 laws/bad-rot90 | grep -F '"counterexample":[[[1,2,3],[4,5,6]]]'
check 0 laws/grid-law --cases '[[[[1,2],[3,4]]],[[[0]]]]' | grep -F '"checked":2'
check 1 laws/grid-law --cases '[]' | grep -F '"status":"unknown"'
check 0 laws/scaled --assume bound | grep -F '"checked":801' | grep -F '"cache":"miss"'
check 1 laws/scaled --assume bound --policy none | grep -F '"reason":"axiom"'
check 1 laws/scaled --assume bound --policy bogus | grep -F '"status":"unknown"'
check 1 laws/scaled --machine | grep -F '"status":"unknown"'
check 1 laws/scaled --assume bound --machine --policy none | grep -F '"semantics":"signed-64-bit-word-with-bigint-fallback"' | grep -F '"reason":"axiom"'
check 1 laws/swapped --assume bound | grep -F '"counterexample":[0,1]'

# Only the helper changes, and the normalized program still has two reversals.
sed -i 's/flip \[xs\] (reverse xs)/flip [items] (reverse items)/' src/laws.ec
check 0 laws/restore | grep -F '"cache":"miss"'
sed -i 's/(flip (flip xs))/(flip xs)/' src/laws.ec
check 1 laws/restore | grep -F '"observed":[2,1]'
