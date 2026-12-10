#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -n "${ELS_BIN:-}" ]; then
  ELS="$ELS_BIN"
else
  TMP_WRAP="$(mktemp)"
  printf '#!/usr/bin/env bash
exec ec run "%s/els.ec" -- "$@"
' "$SCRIPT_DIR" > "$TMP_WRAP"
  chmod +x "$TMP_WRAP"
  ELS="$TMP_WRAP"
fi
PASS=0
FAIL=0

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP" "${TMP_WRAP:-}"' EXIT

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: $desc"
    echo "  expected: $(printf '%q' "$expected")"
    echo "  actual:   $(printf '%q' "$actual")"
  fi
}

assert_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if printf '%s' "$haystack" | grep -qF -- "$needle"; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: $desc"
    echo "  expected to contain: $needle"
    echo "  actual: $haystack"
  fi
}

assert_not_contains() {
  local desc="$1" needle="$2" haystack="$3"
  if ! printf '%s' "$haystack" | grep -qF -- "$needle"; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: $desc"
    echo "  expected NOT to contain: $needle"
    echo "  actual: $haystack"
  fi
}

# Build rich fixture tree
mkdir -p "$TMP/dir_b/nested" "$TMP/dir_a" "$TMP/empty_dir"
printf 'hello' > "$TMP/alpha.txt"
printf '%0.sX' {1..2500} > "$TMP/big.ec"
printf '#!/bin/sh\necho hi\n' > "$TMP/run.sh"
chmod 755 "$TMP/run.sh"
printf 'hidden' > "$TMP/.secret"
printf 'nested' > "$TMP/dir_b/nested/leaf.md"
printf 'file_in_a' > "$TMP/dir_a/item.rs"
ln -s alpha.txt "$TMP/link_ok"
ln -s does_not_exist "$TMP/link_broken"
chmod 1755 "$TMP/empty_dir"

# Set deterministic mtimes for -t tests
touch -d "2024-01-01 00:00:00 UTC" "$TMP/alpha.txt"
touch -d "2026-06-01 12:00:00 UTC" "$TMP/big.ec"
touch -d "2025-06-01 12:00:00 UTC" "$TMP/run.sh"

# 1. Default piped output (one-per-line, sorted, no dotfiles)
out="$("$ELS" "$TMP")"
assert_eq "default piped sorted without dotfiles" \
  "$(printf 'alpha.txt\nbig.ec\ndir_a\ndir_b\nempty_dir\nlink_broken\nlink_ok\nrun.sh')" \
  "$out"

# 2. -A (almost-all: includes .secret, excludes . and ..)
out="$("$ELS" -A "$TMP")"
assert_contains "-A includes dotfile" ".secret" "$out"
assert_not_contains "-A excludes dot" "$(printf '^\.$')" "$out"
first_line="$(printf '%s\n' "$out" | head -n 1)"
assert_eq "-A first entry is .secret" ".secret" "$first_line"

# 3. -a (all: includes . and .. and .secret)
out="$("$ELS" -a "$TMP")"
first_two="$(printf '%s\n' "$out" | head -n 2)"
assert_eq "-a starts with . and .." "$(printf '.\n..')" "$first_two"
assert_contains "-a includes .secret" ".secret" "$out"

# 4. --dirs-first / --group-directories-first
out="$("$ELS" --dirs-first "$TMP")"
first_three="$(printf '%s\n' "$out" | head -n 3)"
assert_eq "--dirs-first puts directories first" "$(printf 'dir_a\ndir_b\nempty_dir')" "$first_three"

# 5. -S (size descending) and -Sr (size ascending)
out="$("$ELS" -S "$TMP/alpha.txt" "$TMP/big.ec" "$TMP/run.sh")"
assert_eq "-S sorts largest first" "$(printf '%s\n%s\n%s' "$TMP/big.ec" "$TMP/run.sh" "$TMP/alpha.txt")" "$out"
out="$("$ELS" -Sr "$TMP/alpha.txt" "$TMP/big.ec" "$TMP/run.sh")"
assert_eq "-Sr sorts smallest first" "$(printf '%s\n%s\n%s' "$TMP/alpha.txt" "$TMP/run.sh" "$TMP/big.ec")" "$out"

# 6. -t (mtime newest first) and -tr (oldest first)
out="$("$ELS" -t "$TMP/alpha.txt" "$TMP/big.ec" "$TMP/run.sh")"
assert_eq "-t sorts newest first" "$(printf '%s\n%s\n%s' "$TMP/big.ec" "$TMP/run.sh" "$TMP/alpha.txt")" "$out"
out="$("$ELS" -tr "$TMP/alpha.txt" "$TMP/big.ec" "$TMP/run.sh")"
assert_eq "-tr sorts oldest first" "$(printf '%s\n%s\n%s' "$TMP/alpha.txt" "$TMP/run.sh" "$TMP/big.ec")" "$out"

# 7. -X (sort by extension)
out="$("$ELS" -X "$TMP/alpha.txt" "$TMP/big.ec" "$TMP/run.sh")"
assert_eq "-X sorts by extension" "$(printf '%s\n%s\n%s' "$TMP/big.ec" "$TMP/run.sh" "$TMP/alpha.txt")" "$out"

# 8. -F (classify) and -p (slash dirs)
out="$("$ELS" -F "$TMP")"
assert_contains "-F marks dir /" "dir_a/" "$out"
assert_contains "-F marks exec *" "run.sh*" "$out"
assert_contains "-F marks symlink @" "link_ok@" "$out"
out="$("$ELS" -p "$TMP")"
assert_contains "-p marks dir /" "dir_a/" "$out"
assert_not_contains "-p does not mark exec *" "run.sh*" "$out"

# 9. -l (long format), -h (human), -n (numeric), -g/-o, sticky bit, symlink arrow
out="$("$ELS" -lhH --total "$TMP")"
assert_contains "-lH prints header" "Permissions" "$out"
assert_contains "-lh prints human size 2.4K" "2.4K" "$out"
assert_contains "-l shows symlink target" "link_ok -> alpha.txt" "$out"
assert_contains "-l shows broken symlink target" "link_broken -> does_not_exist" "$out"
assert_contains "-l shows sticky bit t" "drwxr-xr-t" "$out"
assert_contains "--total shows item summary" "total 8 items (3 dirs, 5 files)" "$out"

out_n="$("$ELS" -n "$TMP/alpha.txt")"
assert_contains "-n shows numeric uid" "$(id -u)" "$out_n"

# 10. -L (dereference symlink)
out_L="$("$ELS" -lL "$TMP/link_ok")"
assert_contains "-lL shows regular file mode" "-rw-r--r--" "$out_L"
assert_not_contains "-lL omits arrow" "->" "$out_L"

# 11. -d (directory itself)
out_d="$("$ELS" -d "$TMP/dir_a")"
assert_eq "-d lists dir itself" "$TMP/dir_a" "$out_d"

# 12. -C and -x multi-column layout
out_C="$(COLUMNS=60 "$ELS" -C "$TMP")"
line_count_C="$(printf '%s\n' "$out_C" | wc -l)"
if [ "$line_count_C" -lt 8 ]; then
  PASS=$((PASS + 1))
else
  FAIL=$((FAIL + 1))
  echo "FAIL: -C should pack into multiple columns, got $line_count_C lines"
fi
out_x="$(COLUMNS=40 "$ELS" -x "$TMP")"
first_row_x="$(printf '%s\n' "$out_x" | head -n 1)"
assert_contains "-x puts alpha.txt and big.ec on first row" "alpha.txt" "$first_row_x"
assert_contains "-x puts big.ec on first row" "big.ec" "$first_row_x"

# 13. -T / --tree with --level
out_tree="$("$ELS" -T "$TMP")"
assert_contains "--tree shows box branch" "├── " "$out_tree"
assert_contains "--tree shows leaf" "leaf.md" "$out_tree"
out_tree_l1="$("$ELS" -T --level=1 "$TMP")"
assert_contains "--tree --level=1 shows dir_b" "dir_b" "$out_tree_l1"
assert_not_contains "--tree --level=1 hides nested leaf" "leaf.md" "$out_tree_l1"

# 14. -R (recursive)
out_R="$("$ELS" -R "$TMP")"
assert_contains "-R includes nested dir header" "$TMP/dir_b/nested:" "$out_R"
assert_contains "-R lists leaf.md" "leaf.md" "$out_R"

# 15. --color=always and --color=never / NO_COLOR
out_col="$("$ELS" --color=always "$TMP")"
assert_contains "--color=always emits ANSI escape" $'\033[' "$out_col"
out_nocol="$(NO_COLOR=1 "$ELS" --color=auto "$TMP")"
assert_not_contains "NO_COLOR suppresses ANSI escape" $'\033[' "$out_nocol"

# 16. --icons (unicode & emoji)
out_ic="$("$ELS" --icons "$TMP")"
assert_contains "--icons shows enchant star for .ec" "✦ big.ec" "$out_ic"
assert_contains "--icons shows dir triangle" "▸ dir_a" "$out_ic"
out_em="$("$ELS" --icons=emoji "$TMP")"
assert_contains "--icons=emoji shows folder" "📁 dir_a" "$out_em"

# 17. --json (valid JSON with expected fields)
out_json="$("$ELS" --json "$TMP")"
assert_contains "--json contains permissions" '"permissions":"-rwxr-xr-x"' "$out_json"
assert_contains "--json contains broken_link true" '"broken_link":true' "$out_json"
assert_contains "--json contains link_target" '"link_target":"alpha.txt"' "$out_json"

# 18. --git in a real git repo
mkdir -p "$TMP/repo/sub"
git -C "$TMP/repo" init -q
git -C "$TMP/repo" config user.email "test@example.com"
git -C "$TMP/repo" config user.name "Test"
printf 'v1\n' > "$TMP/repo/tracked.txt"
printf 'v1\n' > "$TMP/repo/sub/inner.txt"
git -C "$TMP/repo" add .
git -C "$TMP/repo" commit -q -m "init"
printf 'v2\n' > "$TMP/repo/tracked.txt"
printf 'new\n' > "$TMP/repo/untracked.txt"
printf 'v2\n' > "$TMP/repo/sub/inner.txt"
out_git="$("$ELS" -l --git "$TMP/repo")"
assert_contains "--git marks modified file" " M tracked.txt" "$out_git"
assert_contains "--git marks untracked file" "?? untracked.txt" "$out_git"
assert_contains "--git rolls up dirty dir" " M sub" "$out_git"

# 19. Error handling & exit codes
set +e
err_out="$("$ELS" "$TMP/nope" 2>&1)"
rc=$?
set -e
assert_eq "non-existent path exits 2" "2" "$rc"
assert_contains "non-existent path prints error" "els: cannot access" "$err_out"

set +e
bad_opt="$("$ELS" --totally-bogus 2>&1)"
rc2=$?
set -e
assert_eq "unknown option exits 2" "2" "$rc2"
assert_contains "unknown option prints error" "unrecognized option" "$bad_opt"

# 20. --help and --version
out_v="$("$ELS" --version)"
assert_contains "--version outputs version" "els 0.1.0" "$out_v"
out_h="$("$ELS" --help)"
assert_contains "--help outputs USAGE" "USAGE:" "$out_h"

echo "========================================"
echo "els test suite: $PASS passed, $FAIL failed"
echo "========================================"
[ "$FAIL" -eq 0 ]
