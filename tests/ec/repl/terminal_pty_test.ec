(ns test.ec.repl.terminal-pty-test
  "Runs the pseudo-terminal end-to-end checks for `ec repl` so `ec test all`
  covers them: prompt shown before input, one prompt per blank Enter (no
  `user=> user=> user=>`), Left-arrow insertion and Up-arrow history.

  The cases live in tests/scripts/repl_pty.sh because they need a real PTY
  (Python pty on macOS, util-linux `script` elsewhere) and must wait for screen output between keystrokes,
  which `ec.sys/cmd` (run to completion, piped stdin) cannot do. The script
  prints SKIP and exits 0 when util-linux `script` is missing on Linux.")

(let [[out code] (ec.sys/cmd "bash" ["tests/scripts/repl_pty.sh"] {:stderr_to_stdout true})]
  (when (not= code 0)
    (throw (str "repl_pty.sh failed (exit " code "):\n" out))))
