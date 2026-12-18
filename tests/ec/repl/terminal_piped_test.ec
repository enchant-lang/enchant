(ns test.ec.repl.terminal-piped-test
  "Regression guard: `ec repl` with piped (non-TTY) stdin must keep behaving as
  before line editing was added. Values print, blank lines are harmless,
  multi-line forms are joined, meta commands work and EOF exits cleanly.

  Each case boots `<checkout>/bin/ec repl` in a fresh empty temporary folder
  (no env.ec, no .enchant/realm.sock), so it never attaches to a realm that
  another process is serving from the checkout.
  Exact transcripts were recorded on branch feat/repl-line-editing at 068b05efd."
  (:require [dev.test :as t]))

(def ^:private ec-bin (str (ec.sys/cwd) "/bin/ec"))

(def ^:private failures (atom []))

(defn- check [label actual expected]
  (when (not= actual expected)
    (swap! failures conj (str label ":\n    expected " (pr-str expected) "\n    got      " (pr-str actual)))))

(defn- check-true [label ok detail]
  (when-not ok
    (swap! failures conj (str label ": " detail))))

(defn- run-repl
  "Run `ec repl` with `input` piped on stdin. Returns {:out stdout :code exit}."
  [input]
  (let [dir (str (ec.sys/tmp-dir) "/ec-repl-piped-" (ec.sys/env "USER") "-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p dir)
    (let [[out code] (ec.sys/cmd ec-bin ["repl"] {:cd dir :stdin input
                                                  :env {"ENCHANT_NATIVE_BIN" nil}})]
      {:out out :code code})))

(defn- body
  "Transcript after the banner line (the banner names the temp folder)."
  [out]
  (let [i (ec.str/index-of out "\n")]
    (if i (ec.str/subs out (+ i 1) (count out)) out)))

(defn- banner? [out]
  (ec.str/starts-with? out "Enchant Smart Realm REPL ("))

;; 1. One value, then EOF.
(let [{:keys [out code]} (run-repl "(+ 1 2)\n")]
  (check "single form: exit code" code 0)
  (check-true "single form: banner first" (banner? out) (pr-str out))
  ;; Prompt, then value; the final prompt is left open when stdin closes.
  (check "single form: transcript" (body out) "user=> 3\nuser=> "))

;; 2. Several forms, one per line; a blank line between them changes nothing
;;    visible except one extra prompt (the blank line re-prompts).
(let [{:keys [out code]} (run-repl "(+ 1 2)\n\n(str \"a\" \"b\")\n")]
  (check "blank line: exit code" code 0)
  (check "blank line: transcript" (body out) "user=> 3\nuser=> user=> \"ab\"\nuser=> "))

;; 3. A form split over lines uses the continuation prompt and evaluates once.
(let [{:keys [out code]} (run-repl "(+ 1\n 2\n 3)\n")]
  (check "multi-line: exit code" code 0)
  (check "multi-line: transcript" (body out) "user=> ... ... 6\nuser=> "))

;; 4. Definitions persist across lines.
(let [{:keys [out]} (run-repl "(def x 41)\n(inc x)\n")]
  (check-true "def then use: 42 printed" (ec.str/contains? (body out) "42\n") (pr-str out)))

;; 5. :quit stops before later input is read.
(let [{:keys [out code]} (run-repl ":quit\n(+ 1 2)\n")]
  (check "quit: exit code" code 0)
  (check "quit: nothing after quit is evaluated" (body out) "user=> "))

;; 6. Text that looks like terminal escape codes is NOT interpreted when stdin is
;;    not a terminal: the line editor must only engage on a TTY. Here the ESC[D
;;    bytes inside a string literal reach the reader untouched.
(let [{:keys [out]} (run-repl "(count \"a\u001b[Db\")\n")]
  (check "non-tty: escape bytes inside a string are kept (5 chars)" (body out) "user=> 5\nuser=> "))

;; 7. Empty input: banner, one prompt, clean exit.
(let [{:keys [out code]} (run-repl "")]
  (check "empty stdin: exit code" code 0)
  (check "empty stdin: transcript" (body out) "user=> "))

;; 8. The debugger break loop reads from the same stdin: an unbound call
;;    suspends, prints the DBG prompt, :abort returns to the top level and the
;;    next form is evaluated normally.
(let [{:keys [out code]} (run-repl "(nope-fn-piped-test 1)\n:abort\n(+ 1 2)\n")]
  (check "debugger: exit code" code 0)
  (check-true "debugger: condition shown"
              (ec.str/contains? out "unknown builtin/symbol: nope-fn-piped-test") (pr-str out))
  (check-true "debugger: DBG prompt, abort, then top level resumes"
              (ec.str/ends-with? out "DBG:1=> error: aborted\nuser=> 3\nuser=> ") (pr-str out)))

(when (seq @failures)
  (throw (str "terminal-piped: " (count @failures) " check(s) failed:\n  "
              (ec.str/join "\n  " @failures))))
