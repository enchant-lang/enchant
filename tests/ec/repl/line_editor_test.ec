(ns test.ec.repl.line-editor-test
  "Unit tests for the pure line editor behind `ec repl` (dev.repl.line-editor).

  Contract: research/repl-line-editing/iex-analogue.ec.org section 6.
    (decode-keys s)        -> vector of key events (:left :right :up :down :home :end
                              :backspace :delete :enter :eof :interrupt, or {:char c})
    (new-state history)    -> {:buf \"\" :cursor 0 :history history :hist-idx nil}
    (apply-key state key)  -> new state; :draft holds the in-progress line while
                              browsing history; :done is :enter / :interrupt / :eof
    (add-history h line)   -> h with the trimmed line conj'ed unless blank or a repeat
  Cursor positions count characters, not bytes. History is oldest first.

  Every check runs; failures are collected and reported together at the end."
  (:require [dev.repl.line-editor :as le]))

(def ^:private failures (atom []))

(defn- check [label actual expected]
  (when (not= actual expected)
    (swap! failures conj (str label ": expected " (pr-str expected) " got " (pr-str actual)))))

(defn- typed
  "State after applying `keys` in order to (new-state history)."
  ([keys] (typed [] keys))
  ([history keys] (reduce le/apply-key (le/new-state history) keys)))

(defn- text-keys [s] (mapv (fn [c] {:char (str c)}) s))

(defn- view [st] [(:buf st) (:cursor st)])

(def ESC "\u001b")

;; ── 1. Decoder: arrows, Home/End, Delete (CSI "ESC [" and SS3 "ESC O") ─────────

(check "decode CSI up ESC[A"     (le/decode-keys (str ESC "[A")) [:up])
(check "decode CSI down ESC[B"   (le/decode-keys (str ESC "[B")) [:down])
(check "decode CSI right ESC[C"  (le/decode-keys (str ESC "[C")) [:right])
(check "decode CSI left ESC[D"   (le/decode-keys (str ESC "[D")) [:left])
(check "decode SS3 up ESC OA"    (le/decode-keys (str ESC "OA")) [:up])
(check "decode SS3 down ESC OB"  (le/decode-keys (str ESC "OB")) [:down])
(check "decode SS3 right ESC OC" (le/decode-keys (str ESC "OC")) [:right])
(check "decode SS3 left ESC OD"  (le/decode-keys (str ESC "OD")) [:left])
(check "decode CSI home ESC[H"   (le/decode-keys (str ESC "[H")) [:home])
(check "decode CSI end ESC[F"    (le/decode-keys (str ESC "[F")) [:end])
(check "decode SS3 home ESC OH"  (le/decode-keys (str ESC "OH")) [:home])
(check "decode SS3 end ESC OF"   (le/decode-keys (str ESC "OF")) [:end])
(check "decode delete ESC[3~"    (le/decode-keys (str ESC "[3~")) [:delete])

;; ── 2. Decoder: control bytes ───────────────────────────────────────────────

(check "decode DEL 0x7f as backspace"    (le/decode-keys "\u007f") [:backspace])
(check "decode Ctrl-H 0x08 as backspace" (le/decode-keys "\u0008") [:backspace])
(check "decode Ctrl-A as home"           (le/decode-keys "\u0001") [:home])
(check "decode Ctrl-E as end"            (le/decode-keys "\u0005") [:end])
(check "decode Ctrl-B as left"           (le/decode-keys "\u0002") [:left])
(check "decode Ctrl-F as right"          (le/decode-keys "\u0006") [:right])
(check "decode Ctrl-P as up"             (le/decode-keys "\u0010") [:up])
(check "decode Ctrl-N as down"           (le/decode-keys "\u000e") [:down])
(check "decode Ctrl-C as interrupt"      (le/decode-keys "\u0003") [:interrupt])
(check "decode Ctrl-D as eof"            (le/decode-keys "\u0004") [:eof])
(check "decode CR as enter"              (le/decode-keys "\r") [:enter])
(check "decode LF as enter"              (le/decode-keys "\n") [:enter])
(check "decode CRLF as ONE enter"        (le/decode-keys "\r\n") [:enter])
(check "decode CR CR as two enters"      (le/decode-keys "\r\r") [:enter :enter])

;; ── 3. Decoder: printable text, UTF-8, mixed chunks, unknown sequences ──────

(check "decode plain text one event per char" (le/decode-keys "ab") [{:char "a"} {:char "b"}])
(check "decode multi-byte UTF-8 as one char"  (le/decode-keys "é") [{:char "é"}])
(check "decode empty chunk"                   (le/decode-keys "") [])
(check "decode mixed text and escape a ESC[D b"
       (le/decode-keys (str "a" ESC "[Db"))
       [{:char "a"} :left {:char "b"}])
(check "decode mixed chunk: text, two lefts, text, enter"
       (le/decode-keys (str "abc" ESC "[D" ESC "[DX\r"))
       [{:char "a"} {:char "b"} {:char "c"} :left :left {:char "X"} :enter])
(check "decode up then enter in one chunk"
       (le/decode-keys (str ESC "[A\r")) [:up :enter])
(check "decode drops unknown complete CSI (F5 ESC[15~) and keeps neighbours"
       (le/decode-keys (str "a" ESC "[15~b")) [{:char "a"} {:char "b"}])
(check "decode does not leak escape bytes as chars (no 'A' from ESC[A)"
       (some (fn [k] (and (map? k) (contains? #{"A" "[" ESC} (:char k))))
             (le/decode-keys (str ESC "[A" ESC "[B" ESC "[C" ESC "[D")))
       nil)

;; ── 4. new-state ────────────────────────────────────────────────────────────

(check "new-state shape"
       (le/new-state ["(+ 1 2)"])
       {:buf "" :cursor 0 :history ["(+ 1 2)"] :hist-idx nil})

;; ── 5. Insertion and cursor movement ────────────────────────────────────────

(check "insert appends and advances cursor" (view (typed (text-keys "abc"))) ["abc" 3])
(check "insert in the middle: abc, left, left, X -> aXbc with cursor after X"
       (view (typed (concat (text-keys "abc") [:left :left] (text-keys "X"))))
       ["aXbc" 2])
(check "left clamps at column 0"
       (view (typed (concat (text-keys "ab") [:left :left :left :left])))
       ["ab" 0])
(check "insert at column 0 after clamped left"
       (view (typed (concat (text-keys "ab") [:left :left :left] (text-keys "Z"))))
       ["Zab" 1])
(check "right clamps at end of line"
       (view (typed (concat (text-keys "ab") [:right :right])))
       ["ab" 2])
(check "left then right returns to same column"
       (view (typed (concat (text-keys "abc") [:left :left :right])))
       ["abc" 2])
(check "left on empty buffer is a no-op" (view (typed [:left])) ["" 0])
(check "right on empty buffer is a no-op" (view (typed [:right])) ["" 0])
(check "home moves to column 0" (view (typed (concat (text-keys "abc") [:home]))) ["abc" 0])
(check "end moves to end after home" (view (typed (concat (text-keys "abc") [:home :end]))) ["abc" 3])
(check "home then insert prefixes" (view (typed (concat (text-keys "bc") [:home] (text-keys "a")))) ["abc" 1])
(check "cursor counts characters not bytes (é is one step)"
       (view (typed (concat (text-keys "éa") [:left :left] (text-keys "x"))))
       ["xéa" 1])

;; ── 6. Backspace and Delete at the edges and in the middle ──────────────────

(check "backspace at end deletes last char" (view (typed (concat (text-keys "abc") [:backspace]))) ["ab" 2])
(check "backspace at column 0 is a no-op"
       (view (typed (concat (text-keys "abc") [:home :backspace]))) ["abc" 0])
(check "backspace on empty buffer is a no-op" (view (typed [:backspace])) ["" 0])
(check "backspace in middle deletes char before cursor"
       (view (typed (concat (text-keys "abc") [:left :backspace]))) ["ac" 1])
(check "delete at end is a no-op" (view (typed (concat (text-keys "abc") [:delete]))) ["abc" 3])
(check "delete at column 0 deletes first char"
       (view (typed (concat (text-keys "abc") [:home :delete]))) ["bc" 0])
(check "delete in middle deletes char under cursor"
       (view (typed (concat (text-keys "abc") [:left :left :delete]))) ["ac" 1])

;; ── 7. History: up/down, draft restore, edges ───────────────────────────────

(def hist ["(+ 1 2)" "(str \"x\")"])  ; oldest first, newest last

(check "up on empty history is a no-op (buffer, cursor, hist-idx)"
       (let [st (typed [] (concat (text-keys "ab") [:up]))]
         [(:buf st) (:cursor st) (:hist-idx st)])
       ["ab" 2 nil])
(check "down on fresh line is a no-op"
       (let [st (typed hist (concat (text-keys "ab") [:down]))]
         [(:buf st) (:cursor st) (:hist-idx st)])
       ["ab" 2 nil])
(check "first up shows newest entry, cursor at end"
       (view (typed hist [:up])) ["(str \"x\")" 9])
(check "second up shows older entry"
       (view (typed hist [:up :up])) ["(+ 1 2)" 7])
(check "up past oldest stays on oldest"
       (view (typed hist [:up :up :up :up])) ["(+ 1 2)" 7])
(check "up, up, down walks back to newer entry"
       (view (typed hist [:up :up :down])) ["(str \"x\")" 9])
(check "first up saves the in-progress line as :draft"
       (:draft (typed hist (concat (text-keys "(def") [:up]))) "(def")
(check "down past newest restores the draft and clears hist-idx"
       (let [st (typed hist (concat (text-keys "(def") [:up :up :down :down]))]
         [(:buf st) (:cursor st) (:hist-idx st)])
       ["(def" 4 nil])
(check "empty draft restored as empty line"
       (view (typed hist [:up :down])) ["" 0])
(check "history browsing does not mutate :history"
       (:history (typed hist [:up :up :down])) hist)
(check "edit a recalled entry then enter submits the edited text"
       (let [st (typed hist [:up :backspace (first (text-keys "!")) :enter])]
         [(:buf st) (:done st)])
       ["(str \"x\"!" :enter])

;; ── 8. Terminating keys: :done ─────────────────────────────────────────────

(check "fresh state is not done" (:done (le/new-state [])) nil)
(check "enter returns the line (buffer kept, :done :enter)"
       (let [st (typed (concat (text-keys "abc") [:left :left] (text-keys "X") [:enter]))]
         [(:buf st) (:done st)])
       ["aXbc" :enter])
(check "enter with cursor in the middle submits the whole line"
       (:buf (typed (concat (text-keys "(+ 1 2)") [:home :enter]))) "(+ 1 2)")
(check "enter on empty line is done with empty buffer"
       (let [st (typed [:enter])] [(:buf st) (:done st)]) ["" :enter])
(check "interrupt is done :interrupt" (:done (typed (concat (text-keys "ab") [:interrupt]))) :interrupt)
(check "eof (Ctrl-D) on empty buffer is done :eof" (:done (typed [:eof])) :eof)
(check "eof (Ctrl-D) on non-empty buffer acts as forward delete, not done"
       (let [st (typed (concat (text-keys "abc") [:home :eof]))]
         [(:buf st) (:cursor st) (:done st)])
       ["bc" 0 nil])

;; ── 9. Decoder + editor together (what the terminal actually sends) ────────

(check "raw bytes 'abc ESC[D ESC[D X CR' edit to aXbc"
       (let [st (typed (le/decode-keys (str "abc" ESC "[D" ESC "[DX\r")))]
         [(:buf st) (:done st)])
       ["aXbc" :enter])
(check "raw bytes 'ESC[A CR' with history recall the last entry"
       (let [st (typed ["(+ 1 2)"] (le/decode-keys (str ESC "[A\r")))]
         [(:buf st) (:done st)])
       ["(+ 1 2)" :enter])

;; ── 10. add-history ────────────────────────────────────────────────────────

(check "add-history appends newest last"  (le/add-history ["a"] "b") ["a" "b"])
(check "add-history trims the line"       (le/add-history [] "  (+ 1 2)\n") ["(+ 1 2)"])
(check "add-history skips blank lines"    (le/add-history ["a"] "   ") ["a"])
(check "add-history skips immediate repeat" (le/add-history ["a" "b"] "b") ["a" "b"])
(check "add-history keeps a non-adjacent repeat" (le/add-history ["a" "b"] "a") ["a" "b" "a"])

;; ── 11. Tab completion ─────────────────────────────────────────────────────

(check "decode Tab as :tab" (le/decode-keys "\t") [:tab])
(check "tab key alone does not change the line"
       (view (typed (concat (text-keys "ma") [:tab]))) ["ma" 2])
(check "word-at-cursor after an open paren"
       (le/word-at-cursor (typed (text-keys "(map inc (fil"))) [10 "fil"])
(check "word-at-cursor keeps namespace slash"
       (le/word-at-cursor (typed (text-keys "(str/jo"))) [1 "str/jo"])
(check "word-at-cursor mid-line stops at the cursor"
       (le/word-at-cursor (typed (concat (text-keys "(redu xs)") [:left :left :left :left])))
       [1 "redu"])
(check "word-at-cursor empty after space"
       (le/word-at-cursor (typed (text-keys "(map "))) [5 ""])
(check "common-prefix" (le/common-prefix ["mapv" "mapcat" "map?"]) "map")
(check "common-prefix of none" (le/common-prefix []) "")
(check "complete single candidate replaces the word"
       (let [r (le/complete (typed (text-keys "(redu")) ["reduce"])]
         [(view (:state r)) (:matches r)])
       [["(reduce" 7] []])
(check "complete inserts before text after the cursor"
       (let [r (le/complete (typed (concat (text-keys "(redu xs)") [:left :left :left :left])) ["reduce"])]
         (view (:state r)))
       ["(reduce xs)" 7])
(check "complete extends to the shared prefix"
       (let [r (le/complete (typed (text-keys "(ma")) ["mapv" "mapcat" "max"])]
         [(view (:state r)) (:matches r)])
       [["(ma" 3] ["mapv" "mapcat" "max"]])
(check "complete extends when the shared prefix is longer"
       (let [r (le/complete (typed (text-keys "(map")) ["mapv" "mapcat"])]
         [(view (:state r)) (:matches r)])
       [["(map" 4] ["mapv" "mapcat"]])
(check "complete extends partial word to the shared prefix"
       (let [r (le/complete (typed (text-keys "(str/jo")) ["str/join" "str/join-lines"])]
         [(view (:state r)) (:matches r)])
       [["(str/join" 9] []])
(check "complete ignores candidates that do not match the word"
       (:matches (le/complete (typed (text-keys "(zz")) ["map" "max"])) [])
(check "complete with no candidates leaves state unchanged"
       (view (:state (le/complete (typed (text-keys "(zz")) []))) ["(zz" 3])
(check "format-columns fits the width"
       (le/format-columns ["aa" "bbbb" "c" "dd"] 13) ["aa    bbbb" "c     dd"])
(check "format-columns one per row when narrow"
       (le/format-columns ["aa" "bb"] 3) ["aa" "bb"])
(check "format-columns empty" (le/format-columns [] 80) [])

;; ── report ─────────────────────────────────────────────────────────────────

(when (seq @failures)
  (throw (str "line-editor: " (count @failures) " check(s) failed:\n  "
              (ec.str/join "\n  " @failures))))
