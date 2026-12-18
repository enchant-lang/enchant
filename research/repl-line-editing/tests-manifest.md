# Tests manifest: `ec repl` duplicate prompts and line editing

Written by agent 2 ("test writer") on branch `feat/repl-line-editing` at HEAD `068b05efd`.
The tests were written before the implementation exists. Nothing outside `tests/` was edited, and nothing was committed.
(The parent asked for this file as `.md`. The repo's AGENTS.md prefers `.ec.org` for research notes, so it could be converted when the work lands.)

The API under test is the one in `research/repl-line-editing/iex-analogue.md` section 6: `decode-keys`, `new-state`, `apply-key` with `:draft` and `:done`, and `add-history`.

Binary used: `./bin/ec`, backed by `runtime/target/release/enchant-native` built from this checkout. The system `/run/current-system/sw/bin/enchant-native` (0.60.41) cannot run this checkout's core: it fails with `unknown builtin/symbol: ec.core.compare/=`.

## Files created

| File | Kind | In `ec test all`? |
|---|---|---|
| `tests/ec/repl/line_editor_test.ec` | Pure unit tests (80 checks) for `dev.repl.line-editor` | yes |
| `tests/ec/repl/terminal_piped_test.ec` | End-to-end, piped (non-TTY) stdin regression guard (8 cases, 16 checks) | yes |
| `tests/scripts/repl_pty.sh` | End-to-end PTY tests (5 cases), run through util-linux `script` | indirectly |
| `tests/ec/repl/terminal_pty_test.ec` | Thin wrapper: runs `repl_pty.sh`, fails if it exits non-zero | yes |

How the test files behave: each `.ec` file runs every check, collects the failures, and throws once at the end with the whole list. This repo's test files are top-level scripts where a throw means failure, so the list shows up in the runner's failure detail. If `script` is missing, the PTY script prints `SKIP` and exits 0.

## How to run

```sh
cd /home/ayman/projects/enchant
work run -- ./bin/ec test tests/ec/repl/line_editor_test.ec
work run -- ./bin/ec test tests/ec/repl/terminal_piped_test.ec
work run -- ./bin/ec test tests/ec/repl/terminal_pty_test.ec      # wraps the script below
work run -- bash tests/scripts/repl_pty.sh [CASE...]             # direct, per-case PASS/FAIL
REPL_PTY_KEEP=/tmp/pty work run -- bash tests/scripts/repl_pty.sh  # keep raw transcripts
```
Settings for the PTY script: `EC_BIN` (default `<checkout>/bin/ec`), `REPL_PTY_TIMEOUT` (60 s, used for boot), `REPL_PTY_PROMPT_WAIT` (5 s), `REPL_PTY_RESULT_WAIT` (15 s).

Why the PTY cases are a shell script: they need a real terminal, and they must *wait for screen output before typing the next keys*. `ec.sys/cmd` runs a process to completion with all of stdin supplied up front, so it can do neither. The script starts `script -q -f -e -E always -c "<ec> repl" /dev/null` in a fresh empty temp folder, feeds keys through a FIFO, and polls the transcript.
- `-E always` keeps the pty's kernel echo on, as in a real terminal. (With `-E never`, echo is off and the bug's visible shape is hidden. Per util-linux 2.42.3, the default `auto` keeps echo on when stdin is not a terminal.)
- "Screen" means each transcript row after this processing: split on LF; within a row, keep the last non-empty CR-separated segment; strip CSI and SS3 escape sequences. This is exact for cooked output and for whole-line ("linenoise-style") redraws.

Harness validation:
- **Positive control:** a fake `ec` built on bash `read -e -p "user=> "` (GNU readline), run with `EC_BIN=/tmp/agent2-fake/fake-ec bash tests/scripts/repl_pty.sh prompt-before-input blank-lines-one-prompt-each left-arrow-insert up-arrow-history` → `PASS` on all four cases. So the harness passes for a real line editor. The debugger case is not modelled by the fake.
- **Unit tests:** checked against a throwaway reference editor kept outside the repo and since deleted. All 80 checks passed. Two deliberate mutations (Left not clamped, CRLF decoded as two Enters) made 4 checks fail with clear messages.
- **Piped test:** a mutant that expected `4` instead of `3` failed with an expected/got diff.

## Current status (before the implementation)

Combined run: `work run -- ./bin/ec test tests/ec/repl/line_editor_test.ec tests/ec/repl/terminal_piped_test.ec tests/ec/repl/terminal_pty_test.ec`
```
  Repl                                                     1/3 passed · 2 failed
    ✗  line_editor                                                       13.5 ms
    ✓  terminal_piped                                                     1.34 s
    ✗  terminal_pty                                                      70.75 s
  ✗ tests/ec/repl/line_editor_test.ec
      require: namespace `dev.repl.line-editor` not found in load_paths
  ✗ tests/ec/repl/terminal_pty_test.ec
      uncaught exception: repl_pty.sh failed (exit 1): ...
```

### `line_editor_test.ec`: FAILS (expected)
It fails because `dev.repl.line-editor` (`packages/dev/src/repl/line_editor.ec`) does not exist yet. What it covers:
- **Decoder, escape sequences:** `ESC[A/B/C/D`, `ESC OA..OD`, `ESC[H`, `ESC[F`, `ESC OH`, `ESC OF`, `ESC[3~`.
- **Decoder, control bytes:** `\x7f` and `\x08` → `:backspace`; `\x01 \x05 \x02 \x06 \x10 \x0e` → `:home :end :left :right :up :down`; `\x03` → `:interrupt`; `\x04` → `:eof`; `\r`, `\n` and `\r\n` → one `:enter` each, while `\r\r` → two.
- **Decoder, other input:** UTF-8 `é` is one char; the empty string decodes to nothing; mixed chunks (`"a ESC[D b"`, `"abc ESC[D ESC[D X \r"`, `"ESC[A \r"`); an unknown `ESC[15~` is dropped; escape bytes never leak through as chars.
- **`new-state`:** the exact map.
- **Editing:** insert in the middle (`abc ← ← X` → `"aXbc"`, cursor 2); Left/Right clamped at both ends and on an empty buffer; Home/End; the cursor counts characters, not bytes; Backspace and Delete at column 0, in the middle, at the end and on an empty buffer.
- **History:**
  - Up on empty history does nothing, and Down on a fresh line does nothing.
  - Up shows the newest entry first, with the cursor at the end of the line.
  - Up past the oldest entry stays on the oldest.
  - The first Up saves the half-typed line as `:draft`, and Down past the newest entry restores it with `:hist-idx nil`.
  - Browsing never changes `:history`.
  - An edited recalled entry is what gets submitted.
- **`:done`:** `:enter` (buffer kept; Enter with the cursor mid-line still submits the whole line); `:interrupt`; `:eof` only when the buffer is empty, otherwise Ctrl-D deletes forward.
- **Decoder plus editor together:** raw bytes for `abc ← ← X ⏎` → `"aXbc"`, and `ESC[A ⏎` recalls the last entry.
- **`add-history`:** appends, trims, skips blank lines and an immediate repeat, keeps a non-adjacent repeat.

### `terminal_piped_test.ec`: PASSES (regression guard; must stay green)
It boots `<checkout>/bin/ec repl` in a fresh empty temp folder, so it never attaches to someone's `.enchant/realm.sock`. It pins exact transcripts recorded today (banner line removed):
| Input | Transcript after the banner |
|---|---|
| `(+ 1 2)\n` | `user=> 3\nuser=> ` |
| `(+ 1 2)\n\n(str "a" "b")\n` | `user=> 3\nuser=> user=> "ab"\nuser=> ` |
| `(+ 1\n 2\n 3)\n` | `user=> ... ... 6\nuser=> ` |
| `(def x 41)\n(inc x)\n` | contains `42\n` |
| `:quit\n(+ 1 2)\n` | `user=> ` (nothing after quit) |
| `(count "a<ESC>[Db")\n` | `user=> 5\nuser=> ` (no key decoding without a TTY) |
| *(empty)* | `user=> ` |
| `(nope-fn-piped-test 1)\n:abort\n(+ 1 2)\n` | condition shown, ends `DBG:1=> error: aborted\nuser=> 3\nuser=> ` |

Note: with piped input, `user=> user=> ` after a blank line is correct, because there is no echo and that is what a cooked reader prints. The fix for the terminal must not change this output. Only the TTY path should change.

### `terminal_pty_test.ec` / `repl_pty.sh`: FAILS, 5 of 5 cases (expected)
```
FAIL prompt-before-input
  FAIL: no 'user=> ' on screen 5s after the banner, before any key was typed (prompt not flushed)
FAIL blank-lines-one-prompt-each
  FAIL: initial prompt not shown before typing
  FAIL: after blank Enter #1: expected 2 prompts on screen, saw 0
  FAIL: after blank Enter #2: expected 3 prompts on screen, saw 0
  FAIL: several prompts on one row: 'user=> user=> user=> :asd'
  FAIL: value :asd not alone on its own row (rows: user=> user=> user=> :asd|)
FAIL debugger-prompt-before-input
  FAIL: no 'DBG:1=> ' on screen 5s after the restarts list, before any key was typed
FAIL left-arrow-insert
  FAIL: typing  a b c Left Left X Enter  did not evaluate aXbc (no :edited-ok result row)
  FAIL: arrow key bytes were echoed as text: abc^[[D^[[DX
FAIL up-arrow-history
  FAIL: expected the value 3 on exactly 2 rows (Up recalls (+ 1 2)), saw 1
  FAIL: arrow key bytes were echoed as text: ^[[A
```
What each case checks:
- `prompt-before-input`: `user=> ` must appear within 5 s of the banner, before any key is typed.
- `blank-lines-one-prompt-each`: after each Enter on an empty line, exactly one more prompt appears right away. Afterwards no row may hold two prompts, and `:asd` must sit alone on its row.
- `debugger-prompt-before-input`: the same contract for `DBG:1=> `.
- `left-arrow-insert`: the setup is `(do (def aXbc :edited-ok) :defined)`. Then the keys `abc ESC[D ESC[D X \r` must print a `:edited-ok` row, and `^[[` must never be echoed. A whole-row match is needed because the echoed setup line also contains `:edited-ok`.
- `up-arrow-history`: `(+ 1 2) \r`, then `ESC[A \r`, must give exactly 2 rows that are `3`.

With the bug, the run takes about 70 s, mostly bounded waits. With a correct editor it should take about 25 s (5 boots).

## Duplicate prompt: reproduction and diagnosis

### Reproduction (real PTY)
```sh
cd "$(mktemp -d)" && mkfifo in
script -q -f -e -E always -c "/home/ayman/projects/enchant/bin/ec repl" /dev/null <in >out 2>&1 &
exec 3>in; sleep 7; cat -v out          # banner only. NO "user=> " although the REPL is waiting
printf '\r' >&3; sleep 1; printf '\r' >&3; sleep 1; printf 'asd\r' >&3; sleep 2; cat -v out
printf ':quit\r' >&3; exec 3>&-
```
The transcript (`cat -v`):
```
Enchant Smart Realm REPL (enchant-project, ns: user) — :help for commands, :quit to exit^M
^M                         <- echo of Enter #1 (no prompt was visible)
^M                         <- echo of Enter #2
asd^M                      <- echo of the typed text
user=> user=> user=> asd^M <- 3 stale prompts flushed together with the VALUE of `asd`
```
This is exactly the user's `user=> user=> user=> asd`. The trailing `asd` there is the evaluation *result*, printed by `println`, not the user's typing.

### Cause
**The prompt is never flushed before the REPL blocks on input.**
1. `run-repl!` (`packages/dev/src/repl/terminal.ec:174`) and `debug-loop!` (`:70`) print the prompt with `print`.
2. `print` goes through `EvalRuntime::emit_out` (`runtime/src/macro_eval.rs:939-972`) to Rust `print!("{}", s)`, with no flush.
3. Rust's `std::io::stdout()` is a `LineWriter`, so the text stays buffered until a `\n` is written.
4. `ec.io/read-line` (`runtime/src/host_ec.rs:7779`) calls `std::io::stdin().read_line` and does **not** flush stdout first. Rust, unlike C stdio, does not tie stdin to stdout.
5. So:
   - The person sees no prompt.
   - Each Enter on an empty line runs `(recur "")`, which appends another `user=> ` to the buffer (terminal.ec:179-180).
   - The next newline-terminated output, usually the result's `println`, flushes all the stacked prompts on one row in front of the value.

The same thing happens to `"... "` (continuation) and `DBG:N=> `.

This rules out three other suspects:
- **Status dispatch:** `{:op "status"}` prints nothing.
- **Debugger loop:** the reproduction doesn't touch it.
- **Echo ordering by itself:** echo is correct. It just comes *before* the late prompts.

It also corrects research §5.1 ("newline echo missing"): the echo is present (the `^M` rows above), and the prompts are the late part.

### What the fix needs
Flush stdout after writing a prompt and before reading. **There is no working `flush` today.** `./bin/ec run` on `(print "x") (flush)` gives `unknown builtin/symbol: flush`, even though `packages/gateway/src/cli.ec:56` calls `(flush)`, so that path is broken too. The candidates are:
- a flush primitive, for example `ec.io/flush`, or flushing inside `ec.io/read-line`;
- writing the prompt with `ec.sys/write-out` (`host_ec.rs:4829`). It writes to the same Rust stdout and calls `flush()`, which also pushes out anything `print` left behind. Verified under a PTY: `(print "a") (ec.sys/write-out "b") (ec.system.process/sleep 1500) (println "c")` shows `ab` on screen at 1 s, before the sleep ends. This needs no Rust change.

In the line-editor design, the editor draws the prompt itself and writes `\r\n` on Enter, as in OTP `edlin:start` / `new_line_finish`. `prompt-before-input`, `blank-lines-one-prompt-each` and `debugger-prompt-before-input` pin exactly this. They pass once prompts are flushed, even before arrow keys work.

### Arrow-key garbage (same reproduction, continued)
`abc^[[D^[[DX` is echoed by the cooked-mode kernel and delivered verbatim. The `[` in `ESC[D` opens a vector literal, so the form stays incomplete. The REPL then sits at `... ` and swallows the following lines, which is why the transcript ends in `user=> ... ... `.

## Notes for the implementer
- These terminal primitives already exist: `ec.tty/isatty?`, `ec.tty/stdout-tty?`, `ec.tty/raw-enter`, `ec.tty/raw-exit`, `ec.tty/read`, `ec.tty/size`, `ec.tty/write`. Example use: `packages/gateway/src/cli.ec` `read-secret`. Note: `raw-enter` is built for full-screen apps (alternate screen, mouse, non-blocking; `pty_vt.rs:421-447`), so line editing needs a line-mode variant.
- `ui.render.terminal` (`packages/ui/src/render/terminal.ec:335+`) already decodes arrow and Home/End keys for the TUI. Per AGENTS.md ("Extend an existing capability first"), consider sharing it.
- Keep the non-TTY path byte-for-byte identical (see the piped table above).
