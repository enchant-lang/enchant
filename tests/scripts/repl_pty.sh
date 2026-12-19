#!/usr/bin/env bash
# PTY end-to-end tests for `ec repl` (duplicate prompts + line editing).
#
# Usage:  bash tests/scripts/repl_pty.sh [CASE...]
#   CASES: prompt-before-input  blank-lines-one-prompt-each  debugger-prompt-before-input
#          left-arrow-insert  up-arrow-history
#   No CASE runs all of them. Exit status 0 only if every selected case passes.
#
# Each case runs `<checkout>/bin/ec repl` inside a real pseudo-terminal (macOS pty or util-linux
# `script`) in a fresh empty temp folder, writes keystrokes through a FIFO, and
# waits for specific output before sending the next keystrokes, the way a person
# reads the screen before typing. The raw transcript (escape sequences included)
# is kept in $REPL_PTY_KEEP (if set) for inspection.
#
# Environment:
#   EC_BIN            ec launcher (default: <checkout>/bin/ec)
#   REPL_PTY_TIMEOUT  seconds to wait for each expected output (default 60)
#   REPL_PTY_KEEP     directory to copy transcripts into (optional)
#   REPL_PTY_PROMPT_WAIT  seconds a prompt may lag the output before it (default 5)
#   REPL_PTY_RESULT_WAIT  seconds to wait for a result once the REPL is up (default 15)
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
EC_BIN="${EC_BIN:-$ROOT/bin/ec}"
TIMEOUT="${REPL_PTY_TIMEOUT:-60}"
SCRIPT_BIN="$(command -v script || true)"
ESC=$'\033'

if [[ "$OSTYPE" != darwin* && -z "$SCRIPT_BIN" ]]; then
  echo "SKIP repl_pty: 'script' not found"
  exit 0
fi

WORK="$(mktemp -d)"
cleanup() {
  [ -n "${PTY_PID:-}" ] && kill "$PTY_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

# ── harness ────────────────────────────────────────────────────────────────

# start_repl NAME: boot `ec repl` under a PTY; keystrokes go to fd 3.
start_repl() {
  CASE="$1"
  DIR="$WORK/$CASE"; mkdir -p "$DIR/root"
  OUT="$DIR/transcript.raw"; : >"$OUT"
  mkfifo "$DIR/in"
  # -E always keeps the pty's ECHO flag on, as in a real terminal (with
  # "never"/"auto" and a non-tty stdin, script turns kernel echo off). Everything
  # in the transcript was written by the pty: kernel echo in cooked mode, or the
  # REPL's own drawing in raw mode.
  local -a args
  if [[ "$OSTYPE" == darwin* ]]; then
    # BSD script requires a tty on stdin. The standard PTY bridge accepts the FIFO.
    args=(python3 -c 'import os, pty, sys; sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))' "$EC_BIN" repl)
  else
    args=("$SCRIPT_BIN" -q -f -e -E always -c "$(printf '%q repl' "$EC_BIN")" /dev/null)
  fi
  ( cd "$DIR/root" && TERM=xterm-256color exec "${args[@]}" ) \
    <"$DIR/in" >"$OUT" 2>&1 &
  PTY_PID=$!
  exec 3>"$DIR/in"
}

# stop_repl: close keyboard, wait for exit (bounded), keep transcript if asked.
stop_repl() {
  exec 3>&-
  local i=0
  while kill -0 "$PTY_PID" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  kill "$PTY_PID" 2>/dev/null; wait "$PTY_PID" 2>/dev/null
  PTY_PID=""
  if [ -n "${REPL_PTY_KEEP:-}" ]; then mkdir -p "$REPL_PTY_KEEP"; cp "$OUT" "$REPL_PTY_KEEP/$CASE.raw"; fi
}

# send BYTES (printf %b-free: pass literal bytes)
send() { printf '%s' "$1" >&3; }

# screen: approximately the final text of each terminal row. Lines split on LF;
# within a line, a CR returns to column 0 and a redraw (prompt + buffer + ESC[K)
# replaces what was there, so the last non-empty CR-separated segment wins.
# CSI/SS3 escape sequences are then removed. Exact for cooked-mode output and
# for whole-line ("linenoise-style") redraws.
screen() {
  awk -v esc="$ESC" '
    { n = split($0, seg, "\r"); last = ""
      for (i = 1; i <= n; i++) {
        s = seg[i]
        gsub(esc "\\[[0-9;?]*[A-Za-z~]", "", s)
        gsub(esc "O.", "", s)
        if (s != "") last = s
      }
      print last }' "$OUT"
}

# count_of FIXED: occurrences of FIXED in the visible screen text.
count_of() { screen | grep -oF -- "$1" | wc -l; }

# wait_count FIXED N: wait until FIXED occurs at least N times. 1 on timeout.
wait_count() {
  local want="$1" n="$2" deadline=$((SECONDS + TIMEOUT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    [ "$(count_of "$want")" -ge "$n" ] && return 0
    kill -0 "$PTY_PID" 2>/dev/null || break
    sleep 0.1
  done
  [ "$(count_of "$want")" -ge "$n" ]
}

# wait_short FIXED N: like wait_count, but bounded by PROMPT_WAIT. Used where the
# expected text follows output already on screen with no extra work (e.g. the
# prompt printed right after the banner), so a long wait would only slow a FAIL.
wait_short() { local TIMEOUT="$PROMPT_WAIT"; wait_count "$@"; }

# count_lines ERE: number of screen rows matching ERE as a whole line.
count_lines() { screen | grep -cxE -- "$1"; }

# wait_lines ERE N: wait until at least N whole rows match ERE.
wait_lines() {
  local deadline=$((SECONDS + TIMEOUT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    [ "$(count_lines "$1")" -ge "$2" ] && return 0
    kill -0 "$PTY_PID" 2>/dev/null || break
    sleep 0.1
  done
  [ "$(count_lines "$1")" -ge "$2" ]
}

FAILED=0
fail() { echo "  FAIL: $*"; FAILED=1; CASE_FAILED=1; }
show() { echo "  --- screen ($CASE), last rows ---"; screen | cat -v | sed 's/^/  | /' | tail -n 15; echo "  ---"; }
boot() {
  start_repl "$1"
  wait_count "$BANNER" 1 && return 0
  fail "banner never appeared within ${TIMEOUT}s"; stop_repl; show; return 1
}

PROMPT="user=> "
BANNER="Enchant Smart Realm REPL ("
PROMPT_WAIT="${REPL_PTY_PROMPT_WAIT:-5}"
# Bound for a result once the REPL is up and has already evaluated a form.
RESULT_WAIT="${REPL_PTY_RESULT_WAIT:-15}"

# ── cases ─────────────────────────────────────────────────────────────────

# The prompt must be on screen BEFORE the REPL blocks waiting for a line.
# Cause of the bug: `print` -> Rust print! into the line-buffered stdout, and
# `ec.io/read-line` does not flush it, so "user=> " stays in the buffer until
# the next newline-terminated output.
case_prompt_before_input() {
  boot prompt-before-input || return
  wait_short "$PROMPT" 1 ||
    fail "no '$PROMPT' on screen ${PROMPT_WAIT}s after the banner, before any key was typed (prompt not flushed)"
  send ":quit"$'\r'
  stop_repl
  [ "$CASE_FAILED" = 1 ] && show
}

# Exactly one new prompt per Enter on an empty line, each shown immediately and
# on its own row. Today: nothing appears, then all buffered prompts are flushed
# together in front of the next value: `user=> user=> user=> :asd`.
case_blank_lines_one_prompt_each() {
  boot blank-lines-one-prompt-each || return
  wait_short "$PROMPT" 1 || fail "initial prompt not shown before typing"
  local k
  for k in 2 3; do
    send $'\r'
    wait_short "$PROMPT" "$k" ||
      fail "after blank Enter #$((k - 1)): expected $k prompts on screen, saw $(count_of "$PROMPT")"
  done
  send '(keyword "asd")'$'\r'
  wait_count ":asd" 1 || fail "value :asd never printed"
  send ":quit"$'\r'
  stop_repl
  local stacked; stacked="$(screen | grep -F -- "$PROMPT$PROMPT" | head -n1)"
  [ -z "$stacked" ] || fail "several prompts on one row: '$stacked'"
  [ "$(count_lines ':asd')" -eq 1 ] || fail "value :asd not alone on its own row (rows: $(screen | grep -F ':asd' | tr '\n' '|'))"
  [ "$CASE_FAILED" = 1 ] && show
}

# The debugger break loop prompt has the same contract as the top-level prompt.
case_debugger_prompt_before_input() {
  boot debugger-prompt-before-input || return
  wait_short "$PROMPT" 1 || sleep 1
  send '(undefined-fn-for-pty-test 1)'$'\r'
  wait_count "Restarts:" 1 || fail "debugger never entered"
  wait_short "DBG:1=> " 1 ||
    fail "no 'DBG:1=> ' on screen ${PROMPT_WAIT}s after the restarts list, before any key was typed"
  send ":abort"$'\r'
  wait_count "aborted" 1 || fail ":abort did not return to the top level"
  send ":quit"$'\r'
  stop_repl
  [ "$CASE_FAILED" = 1 ] && show
}

# Type abc, Left, Left, X, Enter -> the REPL evaluates the symbol aXbc.
case_left_arrow_insert() {
  boot left-arrow-insert || return
  wait_short "$PROMPT" 1 || true          # do not depend on the prompt fix here
  send '(do (def aXbc :edited-ok) :defined)'$'\r'
  wait_lines "(user=> )*:defined" 1 || fail "setup form not evaluated"
  sleep 0.3                               # let the REPL return to reading keys
  send "abc${ESC}[D${ESC}[DX"$'\r'
  # Whole-row match: the echoed setup line also contains ":edited-ok".
  TIMEOUT="$RESULT_WAIT" wait_lines "(user=> )*:edited-ok" 1 ||
    fail "typing  a b c Left Left X Enter  did not evaluate aXbc (no :edited-ok result row)"
  send ":quit"$'\r'
  stop_repl
  if screen | grep -qF -- '^[['; then fail "arrow key bytes were echoed as text: $(screen | grep -F -- '^[[' | head -n1)"; fi
  [ "$CASE_FAILED" = 1 ] && show
}

# Type (+ 1 2) Enter -> 3; then Up, Enter -> (+ 1 2) recalled, 3 printed again.
case_up_arrow_history() {
  boot up-arrow-history || return
  wait_short "$PROMPT" 1 || true
  send '(+ 1 2)'$'\r'
  wait_lines '(user=> )*3' 1 || fail "first (+ 1 2) did not print 3"
  sleep 0.3
  send "${ESC}[A"$'\r'
  TIMEOUT="$RESULT_WAIT" wait_lines '(user=> )*3' 2 || true
  send ":quit"$'\r'
  stop_repl
  local threes; threes="$(count_lines '(user=> )*3')"
  [ "$threes" -eq 2 ] || fail "expected the value 3 on exactly 2 rows (Up recalls (+ 1 2)), saw $threes"
  if screen | grep -qF -- '^[['; then fail "arrow key bytes were echoed as text: $(screen | grep -F -- '^[[' | head -n1)"; fi
  [ "$CASE_FAILED" = 1 ] && show
}

case_tab_complete() {
  boot tab-complete || return
  wait_short "$PROMPT" 1 || true
  send '(def zzq-only 41)'$'\r'
  TIMEOUT="$RESULT_WAIT" wait_lines '[^(]*zzq-only[^)]*' 1 || true   # the def's printed value
  sleep 0.3
  send '(inc zzq-o'; sleep 0.3; send $'\t'; sleep 0.5; send ')'$'\r'
  TIMEOUT="$RESULT_WAIT" wait_lines '(user=> )*42' 1 || fail "Tab did not complete zzq-o to zzq-only: (inc zzq-only) should print 42"
  send ":quit"$'\r'
  stop_repl
  [ "$CASE_FAILED" = 1 ] && show
}

case_tab_lists_matches() {
  boot tab-lists-matches || return
  wait_short "$PROMPT" 1 || true
  send '(ma'; sleep 0.3; send $'\t'
  TIMEOUT="$RESULT_WAIT" wait_lines '.*mapv.*' 1 || fail "Tab on (ma did not list candidates such as mapv"
  send $'\003'; sleep 0.3
  send ":quit"$'\r'
  stop_repl
  screen | grep -E 'mapv' | grep -qE '(^|[[:space:]])max([[:space:]]|$)' || fail "candidate list should show map/mapv/max side by side"
  [ "$CASE_FAILED" = 1 ] && show
}

ALL=(prompt-before-input blank-lines-one-prompt-each debugger-prompt-before-input left-arrow-insert up-arrow-history tab-complete tab-lists-matches)
CASES=("$@"); [ ${#CASES[@]} -eq 0 ] && CASES=("${ALL[@]}")
for c in "${CASES[@]}"; do
  CASE_FAILED=0
  case "$c" in
    prompt-before-input)          case_prompt_before_input ;;
    blank-lines-one-prompt-each)  case_blank_lines_one_prompt_each ;;
    debugger-prompt-before-input) case_debugger_prompt_before_input ;;
    left-arrow-insert)            case_left_arrow_insert ;;
    up-arrow-history)             case_up_arrow_history ;;
    tab-complete)                 case_tab_complete ;;
    tab-lists-matches)            case_tab_lists_matches ;;
    *) echo "unknown case: $c"; FAILED=1; continue ;;
  esac
  if [ "$CASE_FAILED" = 1 ]; then echo "FAIL $c"; else echo "PASS $c"; fi
done
exit $FAILED
