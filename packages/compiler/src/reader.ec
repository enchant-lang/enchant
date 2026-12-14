; reader.bl — turn beam-lisp source text into reader-node trees.
;
; Parsing happens over a charlist so delimiters and escapes remain integer
; codepoints until a complete token or string is converted back to a binary.
;
; THREE entry shapes, ONE read loop (`read-forms*`): `read-string` threads a
; {line col file offset} position through every step and wraps LIST forms in
; {:meta node pos} (the compiler reads these); `read-all` deep-unwraps them for
; callers that only want bare shapes; `read` takes an OPINIONS map and can hand
; a failure back as a value; `read-one` is the single-form entry.
;
; A failure raises a DIAGNOSTIC — `{:diag true :severity :kind :msg :line :col
; :file :offset …}`, the tree's ONE diagnostic shape (packages/compiler/src/diag.ec, whose
; header IS the vocabulary and its invariants) — so `errors/render` draws it,
; a repair pass reads it, and the host edge renders it into whatever its own
; callers still expect. `:msg` is the rendered one-line form
; (`file:line:col: message`), the half that survives the CLI's error path —
; FUP-102's acceptance:
;
;   packages/datom/src/proc/sched.ec:2:3: unterminated collection, expected ) — the (
;     opened here is never closed
;
; The reader raises THAT map, never the host's error struct: a beam-lisp caller
; catches a value it can read, and the host edge — which is shrinking — renders
; one into whatever its own callers still expect.
;
; The position reported is the one a human should LOOK at: the OPENER for an
; unterminated collection (not the end of the file), the offending character for
; a stray or mismatched closer, and the opening quote for an unterminated string.
; `:kind` is filled in for the failures a REPAIR has a move for (close the
; collection, swap the closer, drop the stray, close the quote); the rest carry
; `:kind :syntax` and only a message.
;
; ── the automaton ──────────────────────────────────────────────────────────
;
; The reader is a per-codepoint automaton over the charlist, O(1) per step on
; BOTH backends. The charlist is the representation because it is the one that
; is O(1) per step everywhere: on the BEAM a list cell, and on the native image,
; where text is a Scheme string of codepoints, a pair. A byte-indexed binary
; reader would be O(1) on the BEAM and O(n) per access natively.
;
; Every hot step is a small fixed set of BIF operations that both backends
; inline: `erlang/hd`, `erlang/tl`, `(erlang/=:= xs ())`, integer comparisons
; on a codepoint the step has proved an integer (`erlang/is_integer`, which lets
; the native emitter use fixnum compares), and `erlang/+` on line/column/offset
; counters carried as plain integers. Character classes are integer range
; trees (`delimiter?`), never generic `=`: the language's `case` lowers to a
; chain of generic equality calls, and a tuple class table would have to be a
; top-level constant, which the BOOTSTRAP rule below forbids on the read path.
;
; Tokens, string bodies, regex bodies and raw bodies are SCANNED (a count) and
; then CUT once with `lists/split`, so no per-character cons cell is built for
; the text of a token. A {line col file offset} position tuple is built only at
; a token or form boundary, where a node or a sibling needs it.
;
; Internal steps return Erlang tuples ({form rest pos state}); only the public
; stream entries return the documented vector shapes.

(ns reader
  (:require [reader-node :as rn] [diag]))


(defn- fail!
  "Raise a reader diagnostic — the ONE raiser. The value is the tree's one
   diagnostic shape (diag.bl), so any caller's `(catch e …)` — and `read`'s
   `:diagnostics :collect` — receives something it can read, `errors/render` can
   draw, and a repair pass can dispatch on."
  [kind message pos extra]
  (ec.core.conditions/error (diag/error kind message (diag/from-pos pos) extra)))

(defn- syntax-error
  "Raise an unclassified reader error — `:kind :syntax`, no structure beyond the
   position — when source text cannot form a valid reader tree. The message
   carries `file:line:col` when there is a `pos`, so the failure names WHERE it
   is and not only what it is. A failure a caller must TELL APART (a delimiter
   shape a repair pass would act on) goes through `syntax-fail` with its kind."
  ([message] (fail! :syntax message nil nil))
  ([message pos] (fail! :syntax message pos nil)))

(defn- syntax-fail
  "Raise a reader error of a KNOWN `kind`, with `extra` structure: `:expected`
   (the delimiter the source needed), `:opened-at` (where its collection
   opened), `:closer` (the delimiter actually found), and the caret span.
   These are the failures a repair has a move for, so they must be data — a
   sentence cannot be acted on."
  [kind message pos extra]
  (fail! kind message pos extra))

; --- tuples ------------------------------------------------------------------
;
; Reader nodes, positions and the internal multi-value step results are Erlang
; tuples built directly from proper lists. Quoted templates construct the
; list cells without a call to the variadic core constructor.

(defn- tuple2
  "Build the two-element Erlang tuple used for one key/value pair in a map reader node."
  [a b]
  (ec.core.collections.tuple/from-list `(~a ~b)))

(defn- tuple3 [a b c] (ec.core.collections.tuple/from-list `(~a ~b ~c)))

(defn- tuple4 [a b c d] (ec.core.collections.tuple/from-list `(~a ~b ~c ~d)))

(defn- push
  "`[x | xs]` for a proper list `xs`, without the generic `cons` dispatch."
  [x xs]
  (lists/reverse `(~x) xs))

(defn- node
  "Build a reader-node tuple tagged by `tag` and carrying `value`."
  [tag value]
  (tuple2 tag value))

(defn- symbol-node
  "Build the bare reader node for a symbol whose source spelling is `name`."
  [name]
  (tuple2 :symbol name))

(defn- meta-node
  "The {:meta node m} wrapper — reader-node's `meta-node`, built directly."
  [n m]
  (tuple3 :meta n m))

; --- source positions --------------------------------------------------------
;
; A `pos` is the Erlang tuple {line, col, file, offset} (line and col 1-indexed,
; file a path binary or nil, offset the codepoint index), the SAME shape
; reader.ex threads and reader-node's `node-pos` returns. The reader threads it
; so each form knows where its first character sits, and wraps LIST forms (only
; lists — a list is where evaluation happens, so a list is what an error names)
; in a {:meta, node, pos} wrapper via `meta-node`. Non-list forms stay bare,
; matching the Elixir answer key.
;
; Each `read-*` fn takes the position of its first char and returns the position
; of the head of the source it did NOT consume, so the next sibling starts
; there. Line, column and offset are independent counters: several reader.ex
; quirks below keep a line/column while the offset advances.

(defn- pos-line [pos] (ec.core.collections.tuple/element-at-1 1 pos))
(defn- pos-col  [pos] (ec.core.collections.tuple/element-at-1 2 pos))
(defn- pos-file [pos] (ec.core.collections.tuple/element-at-1 3 pos))
(defn- pos-offset [pos] (ec.core.collections.tuple/element-at-1 4 pos))

(defn- make-pos
  "Build a {line col file offset} position tuple.

   `offset` is the CODEPOINT index of this position in the source — the same unit
   the column counts in, and the same unit `span-rewrite` already indexes by
   (it walks `(String/codepoints src)` and cuts with `subvec`). It is carried so
   a span can slice its own source: `(subvec cps (:offset pos) (:end-offset pos))`
   replaces `(+ (get line-offsets line) (dec col))`, which needed a table built by
   a second pass over every source."
  [line col file offset]
  (tuple4 line col file offset))

(defn- advance-pos
  "Advance a position over ONE consumed codepoint `c`: a newline restarts the
   column at 1 on the next line; anything else advances the column by one. The
   file component is invariant, and the offset advances on EVERY codepoint —
   the offset is a count of source, not of columns."
  [pos c]
  (if (ec.core.compare/= c 10)
    (make-pos (ec.core.numbers/+ (pos-line pos) 1) 1 (pos-file pos) (ec.core.numbers/+ (pos-offset pos) 1))
    (make-pos (pos-line pos) (ec.core.numbers/+ (pos-col pos) 1) (pos-file pos) (ec.core.numbers/+ (pos-offset pos) 1))))

(defn- advance-cols
  "Advance `pos` over `n` consumed codepoints none of which is a newline (a
   token, a pipe run): the column and the offset move by `n`."
  [pos n]
  (make-pos (pos-line pos) (ec.core.numbers/+ (pos-col pos) n) (pos-file pos) (ec.core.numbers/+ (pos-offset pos) n)))

(defn- pos-meta
  "The {:line :col :file :offset} map the compiler reads off a {:meta …} wrapper."
  [pos]
  {:line (pos-line pos) :col (pos-col pos) :file (pos-file pos) :offset (pos-offset pos)})

(defn- pos-meta-span
  "The {:line :col :file :offset :end-line :end-col :end-offset} map: the START
   position `pos` plus the END position `end-pos` (the position just past the
   form's last consumed character). The end coordinates let a diagnostic
   UNDERLINE the whole form, not just point a caret at its head, and the two
   offsets make the span SLICE the source it covers — no line-offset table, no
   line/col arithmetic. Consumers that read only :line/:col are unaffected, and
   an `end-pos` of nil yields the start-only map, identical to `pos-meta`."
  [pos end-pos]
  (if (ec.core.compare/= end-pos nil)
    (pos-meta pos)
    {:line (pos-line pos) :col (pos-col pos) :file (pos-file pos) :offset (pos-offset pos)
     :end-line (pos-line end-pos) :end-col (pos-col end-pos) :end-offset (pos-offset end-pos)}))

(defn- wrap-list-pos
  "Wrap a list node in its source position, exactly as reader.ex does for lists
   (and only lists). `open-pos` is the position of the list's opening delimiter
   or prefix character. The optional `end-pos` (the position just past the
   closing delimiter) records the form's full span for underline diagnostics."
  ([list-node open-pos] (meta-node list-node (pos-meta open-pos)))
  ([list-node open-pos end-pos] (meta-node list-node (pos-meta-span open-pos end-pos))))

; ── character classes ───────────────────────────────────────────────────────
;
; The token stop-set: whitespace and commas plus the structural ( ) [ ] { }
; quote and semicolon. An integer range tree, so a letter is decided by two
; comparisons and nothing is allocated. Non-ASCII codepoints are token
; constituents.
;
; BOOTSTRAP, and the reason there is no table constant. The read path can run
; against a registry OLDER than this file: the boot tier is interned by the very
; generation it replaces, and the reader is reached while a file is being READ —
; before this file's own defs have been interned at all. A var that arrived after
; the installed floor therefore cannot be fetched, and the failure is not a
; missing value but a dead checkout: measured 2026-09-20, the whole tree stopped
; booting with `undefined var: reader/delimiters` — the MODULE from this source,
; the REGISTRY from the floor. A literal cannot go missing.
;
; The rule this records, for the next person who hoists a constant out of a
; reader: on the READ path, everything must be older than the generation being
; replaced. Classes are therefore code, not a `def`.

(defn- delimiter?
  "True when codepoint `c` ends a token: 32 9 10 13 44 40 41 91 93 123 125 34 59."
  [c]
  (if (ec.core.types/integer? c)
    (cond
      (ec.core.compare/> c 125) false
      (ec.core.compare/> c 96) (or (ec.core.compare/= c 123) (ec.core.compare/= c 125))
      (ec.core.compare/> c 59) (or (ec.core.compare/= c 91) (ec.core.compare/= c 93))
      (ec.core.compare/> c 47) (ec.core.compare/= c 59)
      (ec.core.compare/> c 44) false
      :else (or (ec.core.compare/= c 32) (ec.core.compare/= c 40) (ec.core.compare/= c 41) (ec.core.compare/= c 44)
                (ec.core.compare/= c 34) (ec.core.compare/= c 10) (ec.core.compare/= c 9) (ec.core.compare/= c 13)))
    false))

(defn- token-length
  "The number of leading codepoints of `chars` before a delimiter (and, when
   `pipe?`, before a pipe as well)."
  [chars pipe?]
  (loop [xs chars n 0]
    (if (ec.core.compare/= xs ())
      n
      (let [c (ec.core.collections.seq/first xs)]
        (if (or (delimiter? c) (and pipe? (ec.core.compare/= c 124)))
          n
          (recur (ec.core.collections.seq/rest xs) (ec.core.numbers/+ n 1)))))))

(defn- take-token
  "Split a source charlist into `{token-chars rest length}`: the next
   delimiter-bounded token and the unconsumed input. The token is SCANNED, then
   cut once — no per-character cons."
  [chars]
  (let [n (token-length chars false)
        parts (lists/split n chars)]
    (tuple3 (ec.core.collections.tuple/element-at-1 1 parts) (ec.core.collections.tuple/element-at-1 2 parts) n)))

(defn- skip-pos
  "Skip whitespace, commas and `;` line comments, advancing a position over what
   was skipped: `{remaining-chars new-pos}`. One pass; line, column and offset
   are integers until the end, where at most one position is built."
  [chars pos]
  (loop [xs chars line (pos-line pos) col (pos-col pos) off (pos-offset pos) comment? false]
    (if (ec.core.compare/= xs ())
      (tuple2 xs (if (ec.core.compare/= off (pos-offset pos)) pos (make-pos line col (pos-file pos) off)))
      (let [c (ec.core.collections.seq/first xs)]
        (if (ec.core.types/integer? c)
          (cond
            (ec.core.compare/= c 10) (recur (ec.core.collections.seq/rest xs) (ec.core.numbers/+ line 1) 1 (ec.core.numbers/+ off 1) false)
            comment? (recur (ec.core.collections.seq/rest xs) line (ec.core.numbers/+ col 1) (ec.core.numbers/+ off 1) true)
            (or (ec.core.compare/= c 32) (ec.core.compare/= c 44) (ec.core.compare/= c 9) (ec.core.compare/= c 13))
              (recur (ec.core.collections.seq/rest xs) line (ec.core.numbers/+ col 1) (ec.core.numbers/+ off 1) false)
            (ec.core.compare/= c 59) (recur (ec.core.collections.seq/rest xs) line (ec.core.numbers/+ col 1) (ec.core.numbers/+ off 1) true)
            :else (tuple2 xs (if (ec.core.compare/= off (pos-offset pos)) pos (make-pos line col (pos-file pos) off))))
          (tuple2 xs (if (ec.core.compare/= off (pos-offset pos)) pos (make-pos line col (pos-file pos) off))))))))

;; `chars` is already a plain Erlang list (or chardata of such lists), so it
;; goes straight to characters_to_binary.
(defn- chars->string
  "Convert a charlist of Unicode codepoints into the binary string used by beam-lisp values."
  [chars]
  (unicode/characters_to_binary chars))

; --- escapes -----------------------------------------------------------------

(defn- hex-value
  "Return the numeric value of one ASCII hexadecimal digit, or nil when `c` is not hexadecimal."
  [c]
  (if (ec.core.types/integer? c)
    (cond
      (and (ec.core.compare/>= c 48) (ec.core.compare/<= c 57)) (ec.core.numbers/- c 48)
      (and (ec.core.compare/>= c 65) (ec.core.compare/<= c 70)) (ec.core.numbers/- c 55)
      (and (ec.core.compare/>= c 97) (ec.core.compare/<= c 102)) (ec.core.numbers/- c 87)
      :else nil)
    nil))

(defn- parse-hex
  "Convert a non-empty charlist of hexadecimal digits into an integer, or return nil for invalid input."
  [digits]
  (if (ec.core.compare/= digits ())
    nil
    (loop [remaining digits value 0]
      (if (ec.core.compare/= remaining ())
        value
        (let [digit (hex-value (ec.core.collections.seq/first remaining))]
          (if (ec.core.compare/= digit nil)
            nil
            (recur (ec.core.collections.seq/rest remaining) (ec.core.numbers/+ (ec.core.numbers/* value 16) digit))))))))

(defn- valid-codepoint?
  "Return true when integer `n` is a Unicode scalar value that may appear in a string."
  [n]
  (and (ec.core.compare/<= 0 n) (ec.core.compare/<= n 1114111) (or (ec.core.compare/< n 55296) (ec.core.compare/> n 57343))))

(defn- bad-unicode-escape []
  (syntax-error "invalid \\u escape: expected four hex digits or {hex}"))

(defn- parse-unicode-escape
  "Read the body of a `\\u` escape — four hex digits, or one to six inside
   braces — from `chars` and return `{codepoint rest consumed}`, where
   `consumed` counts the body's codepoints. Raises for a malformed escape."
  [chars]
  (if (and (ec.core.types/list? chars) (ec.core.compare/not= chars ()) (ec.core.compare/= 123 (ec.core.collections.seq/first chars)))
    (loop [xs (ec.core.collections.seq/rest chars) value 0 n 0]
      (cond
        (ec.core.compare/= xs ()) (bad-unicode-escape)
        (ec.core.compare/= 125 (ec.core.collections.seq/first xs))
          (if (and (ec.core.compare/>= n 1) (ec.core.compare/<= n 6) (valid-codepoint? value))
            (tuple3 value (ec.core.collections.seq/rest xs) (ec.core.numbers/+ n 2))
            (bad-unicode-escape))
        :else (let [d (hex-value (ec.core.collections.seq/first xs))]
                (if (ec.core.compare/= d nil)
                  (bad-unicode-escape)
                  (recur (ec.core.collections.seq/rest xs) (ec.core.numbers/+ (ec.core.numbers/* value 16) d) (ec.core.numbers/+ n 1))))))
    (loop [xs chars value 0 n 0]
      (cond
        (ec.core.compare/= n 4)
          (if (valid-codepoint? value) (tuple3 value xs 4) (bad-unicode-escape))
        (ec.core.compare/= xs ()) (bad-unicode-escape)
        :else (let [d (hex-value (ec.core.collections.seq/first xs))]
                (if (ec.core.compare/= d nil)
                  (bad-unicode-escape)
                  (recur (ec.core.collections.seq/rest xs) (ec.core.numbers/+ (ec.core.numbers/* value 16) d) (ec.core.numbers/+ n 1))))))))

(defn- escaped-codepoint
  "Translate one ordinary string escape codepoint into the character it denotes."
  [c]
  (cond
    (ec.core.compare/= c 110) 10
    (ec.core.compare/= c 116) 9
    (ec.core.compare/= c 114) 13
    (ec.core.compare/= c 98) 8
    (ec.core.compare/= c 102) 12
    (ec.core.compare/= c 48) 0
    :else c))

(defn- unterminated-string [qpos]
  (syntax-fail :unterminated-string "unterminated string — the source ends before the closing quote" qpos (merge {:closer "\""} (diag/caret (diag/from-pos qpos)))))

(defn- read-string-body
  "Read characters through the closing quote and return `{binary-value
   remaining-source pos' state}`, interpreting string escapes. A string is a
   scalar — never wrapped — so `pos` is threaded only to report where reading
   resumes. `pos` is the position of the first char AFTER the opening quote;
   `qpos` is the position of the opening quote itself, which is what an
   unterminated string must name.

   Text between escapes is a SEGMENT: scanned, then cut once. The value is the
   chardata of segments and escape codepoints, converted once at the end."
  [chars pos qpos state]
  (loop [start chars k 0 xs chars acc () line (pos-line pos) col (pos-col pos) off (pos-offset pos)]
    (if (ec.core.compare/= xs ())
      (unterminated-string qpos)
      (let [c (ec.core.collections.seq/first xs)]
        (if (ec.core.types/integer? c)
          (cond
            (ec.core.compare/= c 34)
              (tuple4 (chars->string (list acc (ec.core.collections.tuple/element-at-1 1 (lists/split k start))))
                      (ec.core.collections.seq/rest xs)
                      (make-pos line (ec.core.numbers/+ col 1) (pos-file pos) (ec.core.numbers/+ off 1))
                      state)
            (ec.core.compare/= c 92)
              (let [tail (ec.core.collections.seq/rest xs)
                    seg (ec.core.collections.tuple/element-at-1 1 (lists/split k start))]
                (cond
                  (ec.core.compare/= tail ()) (unterminated-string qpos)
                  (ec.core.compare/= 117 (ec.core.collections.seq/first tail))
                    (let [u (parse-unicode-escape (ec.core.collections.seq/rest tail))
                          after (ec.core.collections.tuple/element-at-1 2 u)
                          width (ec.core.numbers/+ 2 (ec.core.collections.tuple/element-at-1 3 u))]
                      (recur after 0 after (list acc seg (ec.core.collections.tuple/element-at-1 1 u))
                             line (ec.core.numbers/+ col width) (ec.core.numbers/+ off width)))
                  :else
                    (let [e (ec.core.collections.seq/first tail) after (ec.core.collections.seq/rest tail)]
                      (if (ec.core.compare/= e 10)
                        (recur after 0 after (list acc seg (escaped-codepoint e)) (ec.core.numbers/+ line 1) 1 (ec.core.numbers/+ off 2))
                        (recur after 0 after (list acc seg (escaped-codepoint e)) line (ec.core.numbers/+ col 2) (ec.core.numbers/+ off 2))))))
            (ec.core.compare/= c 10) (recur start (ec.core.numbers/+ k 1) (ec.core.collections.seq/rest xs) acc (ec.core.numbers/+ line 1) 1 (ec.core.numbers/+ off 1))
            :else (recur start (ec.core.numbers/+ k 1) (ec.core.collections.seq/rest xs) acc line (ec.core.numbers/+ col 1) (ec.core.numbers/+ off 1)))
          (recur start (ec.core.numbers/+ k 1) (ec.core.collections.seq/rest xs) acc line (ec.core.numbers/+ col 1) (ec.core.numbers/+ off 1)))))))

; ── raw strings: #|…| and #tag|…| ─────────────────────────────────────────
;
; A raw body is delimited by PIPES and by nothing else. The opener's pipe count
; is the closer's: `#|` ends at the first `|`, `#||` at the first `||`, `#|||` at
; the first `|||`. A run of a DIFFERENT length is body text, so a `#||` body may
; carry a lone `|` (and a `#|` body may carry none): one more pipe buys one more
; pipe of freedom, and the spelling at the call site says which run ends the
; text.
;
; Why the reader and not an escape: the only string literal beam-lisp had was
; `"…"`, so text holding a quote (CSS, JS, SQL, prose, another language) had to
; escape every occurrence — and an escaped quote is exactly what a tool that
; re-escapes content mangles twice. A raw body is verbatim: no escape sequences
; at all, newlines and indentation preserved byte-for-byte.

(defn- pipe-chars
  "A proper Erlang list of `n` pipes (codepoint 124)."
  [n]
  (loop [i 0 acc ()]
    (if (ec.core.compare/= i n) acc (recur (ec.core.numbers/+ i 1) (push 124 acc)))))

(defn- pipe-run
  "Length of the run of pipes (codepoint 124) at the head of `chars`, with the
   source after that run: `{run remaining}`."
  [chars]
  (loop [rem chars n 0]
    (if (and (ec.core.compare/not= rem ()) (ec.core.compare/= 124 (ec.core.collections.seq/first rem)))
      (recur (ec.core.collections.seq/rest rem) (ec.core.numbers/+ n 1))
      (tuple2 n rem))))

; ── regex literals: #"…" ───────────────────────────────────────────────────
;
; Clojure's `#"\d+"` is a pattern whose body is NOT a string literal: escapes
; are the REGEX's, so the reader keeps every backslash and the character after
; it verbatim. `\"` is the one escape the reader itself must see — it does not
; close the body — and it too is kept as written (PCRE reads `\"` as a quote).
;
; The literal reads to `(clojure.re/re-pattern "<body>")`, compiled when the
; form is evaluated, not when it is read: a compiled `%Regex{}` holds a
; reference that OTP will not embed as a module literal, so a read-time value
; could not survive AOT. `clojure.re` is autoloaded by its qualified call, so
; the literal needs no require — exactly as on the JVM, where it is core.

(defn- read-regex-body
  "Read a regex literal's body through its closing quote and return
   `{binary-value remaining-source pos'}`, every character verbatim — so the
   body IS the scanned source prefix. `pos` is the position just past the
   opening quote; `opener-pos` (the `#`) is what an unterminated body names."
  [chars pos opener-pos]
  (loop [xs chars n 0 line (pos-line pos) col (pos-col pos)]
    (cond
      (ec.core.compare/= xs ())
        (syntax-fail :unterminated-string "unterminated regex literal — the source ends before the closing quote" opener-pos (merge {:closer "\""} (diag/caret (diag/from-pos opener-pos))))
      (ec.core.compare/= 34 (ec.core.collections.seq/first xs))
        (tuple3 (chars->string (ec.core.collections.tuple/element-at-1 1 (lists/split n chars)))
                (ec.core.collections.seq/rest xs)
                (make-pos line (ec.core.numbers/+ col 1) (pos-file pos) (ec.core.numbers/+ (pos-offset pos) (ec.core.numbers/+ n 1))))
      (and (ec.core.compare/= 92 (ec.core.collections.seq/first xs)) (ec.core.compare/not= (ec.core.collections.seq/rest xs) ()))
        (if (ec.core.compare/= 10 (ec.core.collections.seq/first (ec.core.collections.seq/rest xs)))
          (recur (ec.core.collections.seq/rest (ec.core.collections.seq/rest xs)) (ec.core.numbers/+ n 2) (ec.core.numbers/+ line 1) 1)
          (recur (ec.core.collections.seq/rest (ec.core.collections.seq/rest xs)) (ec.core.numbers/+ n 2) line (ec.core.numbers/+ col 2)))
      (ec.core.compare/= 10 (ec.core.collections.seq/first xs)) (recur (ec.core.collections.seq/rest xs) (ec.core.numbers/+ n 1) (ec.core.numbers/+ line 1) 1)
      :else (recur (ec.core.collections.seq/rest xs) (ec.core.numbers/+ n 1) line (ec.core.numbers/+ col 1)))))

(defn- read-raw-string-body
  "Read a raw string body to its closing pipe run and return
   `{binary-value remaining-source pos'}`.

   `pipes` is the opener's pipe count and the closer must match it EXACTLY — a
   run of any other length is content, pipes and all. `pos` is the position of
   `chars`'s first character (just past the opening pipes); `opener-pos` is the
   position of the `#`, which is what an unterminated body must name. Nothing is
   interpreted on the way through, so the body IS the scanned source prefix."
  [chars pipes pos opener-pos]
  (loop [xs chars n 0 line (pos-line pos) col (pos-col pos)]
    (cond
      (ec.core.compare/= xs ())
        (let [closer (chars->string (pipe-chars pipes))]
          (syntax-fail :unterminated-raw-string
                       (str "unterminated raw string — " pipes " pipe"
                            (if (ec.core.compare/= 1 pipes) "" "s") " opened it and " closer " never closed it")
                       opener-pos
                       (merge {:closer closer} (diag/caret (diag/from-pos opener-pos)))))
      (ec.core.compare/= 124 (ec.core.collections.seq/first xs))
        (let [r (pipe-run xs) run (ec.core.collections.tuple/element-at-1 1 r) after (ec.core.collections.tuple/element-at-1 2 r)]
          (if (ec.core.compare/= run pipes)
            (tuple3 (chars->string (ec.core.collections.tuple/element-at-1 1 (lists/split n chars)))
                    after
                    (make-pos line (ec.core.numbers/+ col run) (pos-file pos) (ec.core.numbers/+ (pos-offset pos) (ec.core.numbers/+ n run))))
            (recur after (ec.core.numbers/+ n run) line (ec.core.numbers/+ col run))))
      (ec.core.compare/= 10 (ec.core.collections.seq/first xs)) (recur (ec.core.collections.seq/rest xs) (ec.core.numbers/+ n 1) (ec.core.numbers/+ line 1) 1)
      :else (recur (ec.core.collections.seq/rest xs) (ec.core.numbers/+ n 1) line (ec.core.numbers/+ col 1)))))

(defn- split-tag-at-pipes
  "Split `chars` into `[tag-chars pipe-count pipe-start after-pipes]` when a run
   of pipes follows a tag immediately, else nil.

   The tag is scanned with `take-token`'s delimiter set PLUS the pipe itself, so
   `#html|…|` ends the tag at the pipe instead of swallowing it (`|` is an
   ordinary token character everywhere else).

   A nil answer means this is not a raw literal at all, and the caller reads the
   tag exactly as it always did — so an UNREGISTERED `#a|b` still reads as the
   single symbol `#a|b`."
  [chars]
  (let [n (token-length chars true)
        parts (lists/split n chars)
        tag (ec.core.collections.tuple/element-at-1 1 parts)
        pipe-start (ec.core.collections.tuple/element-at-1 2 parts)]
    (when (and (ec.core.compare/not= tag ()) (ec.core.compare/not= pipe-start ()) (ec.core.compare/= 124 (ec.core.collections.seq/first pipe-start)))
      (let [r (pipe-run pipe-start)]
        (tuple4 tag (ec.core.collections.tuple/element-at-1 1 r) n (ec.core.collections.tuple/element-at-1 2 r))))))

; --- numbers -----------------------------------------------------------------

(defn- whole-number
  "Parse token charlist `chars` as a whole integer or float and return nil when any characters remain or parsing fails."
  [chars]
  (let [integer-result (string/to_integer chars)
        integer-value (ec.core.collections.tuple/element-at-1 1 integer-result)
        integer-rest (ec.core.collections.tuple/element-at-1 2 integer-result)]
    (if (and (ec.core.compare/not= integer-value :error) (ec.core.compare/= integer-rest ()))
      integer-value
      (let [float-result (string/to_float chars)
            float-value (ec.core.collections.tuple/element-at-1 1 float-result)
            float-rest (ec.core.collections.tuple/element-at-1 2 float-result)]
        (if (and (ec.core.compare/not= float-value :error) (ec.core.compare/= float-rest ()))
          float-value
          ; Erlang :string.to_float requires a decimal point, so `1e3` / `2E-4`
          ; (valid Clojure/Elixir float syntax, no `.`) fail above. Normalise an
          ; exponent-without-point token by inserting `.0` before the exponent
          ; marker and retrying — matching the genesis Elixir reader's
          ; Float.parse, which accepted `1e3` as 1.0e3.
          (exp-float chars))))))

(defn- suffixed-number
  "Clojure's two numeric suffixes. `123.45M` / `1e3M` is an exact decimal —
   a `BeamLisp.Decimal` value carried in the scalar node like any number.
   `123N` is a bigint, which on the BEAM is just an integer, so the suffix is
   dropped. nil when `chars` carries neither suffix or the body is not a
   number; a malformed body such as `1.2.3M` raises the reader's error, not
   a silent symbol."
  [chars]
  (let [n (ec.core.collections.seq/count chars)]
    (if (ec.core.compare/< n 2)
      nil
      (let [suffix (lists/last chars)
            body (lists/sublist chars (ec.core.numbers/- n 1))
            first-c (ec.core.collections.seq/first body)
            numeric-start? (or (and (ec.core.compare/>= first-c 48) (ec.core.compare/<= first-c 57))
                               (and (or (ec.core.compare/= first-c 45) (ec.core.compare/= first-c 43))
                                    (ec.core.compare/> n 2)
                                    (ec.core.compare/>= (ec.core.collections.seq/first (ec.core.collections.seq/rest body)) 48)
                                    (ec.core.compare/<= (ec.core.collections.seq/first (ec.core.collections.seq/rest body)) 57)))]
        (cond
          (not numeric-start?) nil
          (ec.core.compare/= suffix 77)                                 ; M
            (let [r (BeamLisp.Decimal/parse (chars->string body))]
              (if (ec.core.compare/= r :error)
                (syntax-error (str "invalid decimal literal: " (chars->string chars)))
                (ec.core.collections.tuple/element-at-1 2 r)))
          (ec.core.compare/= suffix 78)                                 ; N
            (let [r (string/to_integer body)]
              (if (and (ec.core.compare/not= (ec.core.collections.tuple/element-at-1 1 r) :error) (ec.core.compare/= (ec.core.collections.tuple/element-at-1 2 r) ()))
                (ec.core.collections.tuple/element-at-1 1 r)
                (syntax-error (str "invalid bigint literal: " (chars->string chars)))))
          :else nil)))))

(defn- exp-float
  "Parse an exponent float whose mantissa has no decimal point (`1e3`, `2E-4`)
   by inserting `.0` before the `e`/`E`; nil when the token is not such a float.
   Works on the raw charlist (list of codepoints): 101 is e, 69 is E, 46 is dot."
  [chars]
  ; `lists:splitwith` splits at the first e/E: {mantissa, exponent-part}.
  (let [split (lists/splitwith (fn [c] (and (ec.core.compare/not= c 101) (ec.core.compare/not= c 69))) chars)
        before (ec.core.collections.tuple/element-at-1 1 split)
        after (ec.core.collections.tuple/element-at-1 2 split)]
    (if (or (ec.core.compare/= after ())                   ; no exponent marker present
            (lists/member 46 before))               ; mantissa already has a dot
      nil
      ; `++` (lists/append) builds a PROPER Erlang list.
      (let [patched (lists/append before (lists/append (list 46 48) after))
            result (string/to_float patched)
            value (ec.core.collections.tuple/element-at-1 1 result)
            rest (ec.core.collections.tuple/element-at-1 2 result)]
        (when (and (ec.core.compare/not= value :error) (ec.core.compare/= rest ())) value)))))

(defn- digit-value
  "The value of one radix digit codepoint: 0-9, then a-z / A-Z as 10-35. nil
   for anything else."
  [c]
  (cond
    (and (ec.core.compare/>= c 48) (ec.core.compare/<= c 57)) (ec.core.numbers/- c 48)
    (and (ec.core.compare/>= c 65) (ec.core.compare/<= c 90)) (ec.core.numbers/- c 55)
    (and (ec.core.compare/>= c 97) (ec.core.compare/<= c 122)) (ec.core.numbers/- c 87)
    :else nil))

(defn- radix-digits
  "The integer the charlist `digits` spells in base `radix`, or nil when it is
   empty or holds a digit that base does not have."
  [digits radix]
  (if (ec.core.compare/= digits ())
    nil
    (loop [remaining digits value 0]
      (if (ec.core.compare/= remaining ())
        value
        (let [d (digit-value (ec.core.collections.seq/first remaining))]
          (if (or (ec.core.compare/= d nil) (ec.core.compare/>= d radix))
            nil
            (recur (ec.core.collections.seq/rest remaining) (ec.core.numbers/+ (ec.core.numbers/* value radix) d))))))))

(defn- strip-n
  "`body` without a trailing bigint `N`, or nil when it has none."
  [body]
  (let [n (ec.core.collections.seq/count body)]
    (when (and (ec.core.compare/> n 1) (ec.core.compare/= 78 (lists/last body)))
      (lists/sublist body (ec.core.numbers/- n 1)))))

(defn- all-decimal?
  "True when every codepoint of the proper list `xs` is an ASCII decimal digit."
  [xs]
  (loop [xs xs]
    (if (ec.core.compare/= xs ())
      true
      (let [c (ec.core.collections.seq/first xs)]
        (if (and (ec.core.compare/>= c 48) (ec.core.compare/<= c 57)) (recur (ec.core.collections.seq/rest xs)) false)))))

(defn- unsigned-integer-literal
  "The value of an unsigned non-decimal integer token, `:invalid` for a token
   that starts with 0 and a digit but is not octal, or nil when `body` is not
   one of these spellings.

     0x1F 0X1F   hexadecimal          0777   octal (a leading 0)
     16r1F 2r101 radix 2..36          …N     bigint suffix, as everywhere"
  [body]
  (if (or (ec.core.compare/= body ()) (ec.core.compare/= (ec.core.collections.seq/rest body) ()))
    nil
    (let [n (ec.core.collections.seq/count body)
          c0 (ec.core.collections.seq/first body)
          c1 (ec.core.collections.seq/first (ec.core.collections.seq/rest body))]
      (cond
        ; 0x / 0X: hexadecimal. N is not a hex digit, so a trailing N is a suffix.
        (and (ec.core.compare/= c0 48) (or (ec.core.compare/= c1 120) (ec.core.compare/= c1 88)))
          (let [digits (ec.core.collections.seq/rest (ec.core.collections.seq/rest body))]
            (or (radix-digits digits 16)
                (let [s (strip-n digits)] (when (ec.core.compare/not= s nil) (radix-digits s 16)))))
        ; 0 then digits: octal. A digit 8 or 9 makes it invalid, not decimal.
        (and (ec.core.compare/= c0 48) (ec.core.compare/>= c1 48) (ec.core.compare/<= c1 57))
          (let [digits (ec.core.collections.seq/rest body)
                s (or (strip-n digits) digits)]
            (if (all-decimal? s)
              (or (radix-digits s 8) :invalid)
              nil))
        ; <radix>r<digits>: the radix is 1-2 decimal digits with no leading 0.
        ; The whole digit run is tried first, so in base 24+ a final N is a
        ; digit (36rZN); otherwise a final N is the bigint suffix (16rFFN).
        (and (ec.core.compare/>= c0 49) (ec.core.compare/<= c0 57))
          (let [rpos (let [r (string/chr body 114)] (if (ec.core.compare/> r 0) r (string/chr body 82)))]
            (when (and (ec.core.compare/>= rpos 2) (ec.core.compare/<= rpos 3) (ec.core.compare/< rpos n))
              (let [radix (radix-digits (lists/sublist body (ec.core.numbers/- rpos 1)) 10)]
                (when (and (ec.core.compare/not= radix nil) (ec.core.compare/>= radix 2) (ec.core.compare/<= radix 36))
                  (let [digits (lists/nthtail rpos body)]
                    (or (radix-digits digits radix)
                        (let [s (strip-n digits)] (when (ec.core.compare/not= s nil) (radix-digits s radix)))))))))
        :else nil))))

(defn- integer-literal
  "`unsigned-integer-literal` with an optional leading `-` or `+` sign."
  [chars]
  (let [sign (ec.core.collections.seq/first chars)
        signed? (or (ec.core.compare/= sign 45) (ec.core.compare/= sign 43))
        v (unsigned-integer-literal (if signed? (ec.core.collections.seq/rest chars) chars))]
    (if (and (ec.core.compare/= sign 45) (ec.core.types/integer? v)) (ec.core.numbers/- 0 v) v)))

(defn- digit? [c] (and (ec.core.types/integer? c) (ec.core.compare/>= c 48) (ec.core.compare/<= c 57)))

(defn- number-start?
  "True when the token `chars` begins like a number — a decimal digit, or a sign
   followed by one. No other token can parse as a number or be refused as a
   malformed one, so every other token goes straight to the symbol path."
  [chars]
  (let [c0 (ec.core.collections.seq/first chars)]
    (or (digit? c0)
        (and (or (ec.core.compare/= c0 45) (ec.core.compare/= c0 43))
             (ec.core.compare/not= (ec.core.collections.seq/rest chars) ())
             (digit? (ec.core.collections.seq/first (ec.core.collections.seq/rest chars)))))))

(defn- digit-led?
  "True when the token `chars` (which is `number-start?`) is spelled like a
   number: it starts with a decimal digit, or it is a sign and a digit followed
   only by letters, digits and dots (`-0o666`). Such a token is a number or a
   mistake, never a symbol. A signed name with other characters (`+1→inc`)
   stays a symbol."
  [chars]
  (or (digit? (ec.core.collections.seq/first chars))
      (loop [xs (ec.core.collections.seq/rest chars)]
        (if (ec.core.compare/= xs ())
          true
          (let [c (ec.core.collections.seq/first xs)]
            (if (or (digit? c) (ec.core.compare/= c 46)
                    (and (ec.core.compare/>= c 65) (ec.core.compare/<= c 90))
                    (and (ec.core.compare/>= c 97) (ec.core.compare/<= c 122)))
              (recur (ec.core.collections.seq/rest xs))
              false))))))

(defn- plain-decimal?
  "True when `chars` is an optionally signed run of decimal digits whose
   unsigned body is a single digit or does not start with 0 — exactly the
   tokens every number rule reads as `string:to_integer` does."
  [chars]
  (let [c0 (ec.core.collections.seq/first chars)
        body (if (or (ec.core.compare/= c0 45) (ec.core.compare/= c0 43)) (ec.core.collections.seq/rest chars) chars)]
    (and (ec.core.compare/not= body ())
         (or (ec.core.compare/= (ec.core.collections.seq/rest body) ()) (ec.core.compare/not= (ec.core.collections.seq/first body) 48))
         (all-decimal? body))))

(defn- classify-number
  "The value of a `number-start?` token, or the reader's error for a token that
   is spelled like a number but is none; a signed name stays a symbol."
  [chars token pos]
  (if (plain-decimal? chars)
    (ec.core.collections.tuple/element-at-1 1 (string/to_integer chars))
    (let [radix (integer-literal chars)
          number (cond
                   (ec.core.types/integer? radix) radix
                   (ec.core.compare/= radix :invalid) nil
                   :else (let [w (whole-number chars)]
                           (if (ec.core.compare/= w nil) (suffixed-number chars) w)))]
      (cond
        (ec.core.compare/not= number nil) number
        ; `0o666`, `08`, `1x`: a token that starts with a digit is a
        ; number or a mistake, never a symbol to look up.
        (digit-led? chars)
          (syntax-error (str "invalid number literal: " token) pos)
        ; A symbol interns an atom downstream: account it.
        :else (do (BeamLisp.AtomGuard/account! token)
                  (symbol-node token))))))

(defn- character-literal
  "Parse a backslash-prefixed token string as one character codepoint, or return nil when the token is not a character literal."
  [token chars]
  (cond
    (ec.core.compare/= token "\\newline") 10
    (ec.core.compare/= token "\\space") 32
    (ec.core.compare/= token "\\tab") 9
    (ec.core.compare/= token "\\return") 13
    (ec.core.compare/= token "\\backspace") 8
    (ec.core.compare/= token "\\formfeed") 12
    (and (ec.core.compare/not= (ec.core.collections.seq/rest chars) ()) (ec.core.compare/= 117 (ec.core.collections.seq/first (ec.core.collections.seq/rest chars))))
      (let [digits (ec.core.collections.seq/rest (ec.core.collections.seq/rest chars)) value (parse-hex digits)]
        (if (and (ec.core.compare/= 4 (ec.core.collections.seq/count digits)) (ec.core.compare/not= value nil))
          value
          (syntax-error (str "invalid character literal: " token))))
    (and (ec.core.compare/not= (ec.core.collections.seq/rest chars) ()) (ec.core.compare/= (ec.core.collections.seq/rest (ec.core.collections.seq/rest chars)) ()))
      (ec.core.collections.seq/first (ec.core.collections.seq/rest chars))
    :else (syntax-error (str "invalid character literal: " token))))

(defn- classify
  "Turn one complete, non-empty atom token charlist into nil, a boolean, number,
   character codepoint, keyword node, or symbol node.

   `pos` (or nil) is where the token starts; a token that begins with a digit
   but is not a number raises a reader error there."
  ([chars] (classify chars nil))
  ([chars pos]
  (let [token (chars->string chars)
        c0 (ec.core.collections.seq/first chars)]
    (cond
      (ec.core.compare/= token "nil") nil
      (ec.core.compare/= token "true") true
      (ec.core.compare/= token "false") false
      ; A keyword interns an atom downstream, so account it against the VM atom
      ; table before returning — the same guard reader.ex applies in
      ; check_atom_safety!. account! samples every :atom_check_interval names
      ; and raises AtomGuard.LimitError past the high-water fraction, turning an
      ; uncatchable full-table VM abort into an ordinary catchable error.
      (ec.core.compare/= c0 58)
        (let [name (chars->string (ec.core.collections.seq/rest chars))]
          ; account with the token AS WRITTEN (":danger", not "danger") so a
          ; limit error names what the user typed
          (BeamLisp.AtomGuard/account! (str ":" name))
          (node :keyword name))
      (ec.core.compare/= c0 92) (character-literal token chars)
      (number-start? chars) (classify-number chars token pos)
      ; A symbol likewise interns an atom downstream: account it too.
      ; A number interns nothing, so it stays outside the guard.
      :else (do (BeamLisp.AtomGuard/account! token)
                (symbol-node token))))))

(defn- pair-items
  "Turn an even sequence of map forms into Erlang key/value tuples, raising when one key lacks a value."
  [items]
  (loop [remaining items acc ()]
    (cond
      (ec.core.compare/= remaining ()) (lists/reverse acc)
      (ec.core.compare/= (ec.core.collections.seq/rest remaining) ()) (syntax-error "map literal has an odd number of forms")
      :else (recur (ec.core.collections.seq/rest (ec.core.collections.seq/rest remaining))
                   (push (tuple2 (ec.core.collections.seq/first remaining) (ec.core.collections.seq/first (ec.core.collections.seq/rest remaining))) acc)))))

(defn- prefix-pos
  "The starting position for a reader-prefix payload. Line and column are `pos`'s
   — the payload is attributed to the PREFIX character, matching reader.ex's
   documented quirk — while the absolute offset is advanced by `width`, the
   number of prefix codepoints the caller consumed. That keeps line/column
   parity intact while making the offset count each prefix character exactly
   once, so `read-next-string`'s slice of the wrapped form is not short."
  [pos width]
  (make-pos (pos-line pos) (pos-col pos) (pos-file pos) (ec.core.numbers/+ (pos-offset pos) width)))

(defn- wrap-prefix
  "Read one form after a reader prefix and return `{list-node remaining pos' state}`.

   `pos0` is the position of the prefix CHARACTER the resulting `(name form)`
   list is wrapped at, exactly as reader.ex positions a quote/deref/unquote list
   at its prefix char. `width` is how many codepoints the prefix consumed: one
   for quote/backtick/`~`/`@`, two for `~@`, and ZERO for `#'` — its caller
   already advanced `pos0` through both chars, so counting again would double.
   The payload is READ from `prefix-pos`: `pos0`'s line and column (the
   documented reader.ex quirk, so the following form inherits the prefix column)
   with its offset advanced by `width`, so every consumed prefix codepoint is
   counted exactly once and a stream slice of the wrapped form is never short."
  [chars name in-fn? pos0 width state]
  (let [s (skip-pos chars (prefix-pos pos0 width))
        remaining (ec.core.collections.tuple/element-at-1 1 s)]
    (if (ec.core.compare/= remaining ())
      (syntax-error (str name " with no following form"))
      (let [r (read-form remaining in-fn? (ec.core.collections.tuple/element-at-1 2 s) state)
            fpos (ec.core.collections.tuple/element-at-1 3 r)]
        (tuple4 (wrap-list-pos (node :list (list (symbol-node name) (ec.core.collections.tuple/element-at-1 1 r))) pos0 fpos)
                (ec.core.collections.tuple/element-at-1 2 r) fpos (ec.core.collections.tuple/element-at-1 4 r))))))

(defn- keyword-node?
  "True when reader node `n` is a {:keyword name} tuple."
  [n]
  (and (ec.core.types/tuple? n) (ec.core.compare/= :keyword (ec.core.collections.tuple/element-at-1 1 n))))

(defn- metadata-key
  "The atom key for one `^{…}` map key, which MUST be a keyword node — matching
   reader.ex's metadata_key. Samples the atom table on the interned name."
  [k]
  (if (keyword-node? k)
    (let [name (ec.core.collections.tuple/element-at-1 2 k)]
      (BeamLisp.AtomGuard/account! name)
      (ec.data.codec/string-to-atom name))
    (syntax-error "metadata map keys must be keywords")))

(defn- metadata-spec
  "Lower the spec form after `^` to a metadata map with atom keys, the shape the
   compiler's var-metadata writer and the type checker consume — mirroring
   reader.ex's metadata_spec:
     ^:kw   → {kw true}         (a keyword node)
     ^Sym   → {:tag {:symbol Sym}}
     ^\"str\" → {:tag \"str\"}      (a bare string scalar)
     ^{…}   → the map itself, keys interned as keyword atoms, values left as
              raw reader forms (the compiler lowers them when they land)."
  [spec]
  (let [tag (when (ec.core.types/tuple? spec) (ec.core.collections.tuple/element-at-1 1 spec))]
    (cond
      (ec.core.compare/= tag :keyword)
        (let [name (ec.core.collections.tuple/element-at-1 2 spec)]
          (BeamLisp.AtomGuard/account! name)
          (maps/from_list (list (tuple2 (ec.data.codec/string-to-atom name) true))))
      (ec.core.compare/= tag :symbol)
        (maps/from_list (list (tuple2 :tag spec)))
      (ec.core.types/binary? spec)
        (maps/from_list (list (tuple2 :tag spec)))
      (ec.core.compare/= tag :map)
        (loop [pairs (ec.core.collections.tuple/element-at-1 2 spec) acc (maps/new)]
          (if (ec.core.compare/= pairs ())
            acc
            (let [pair (ec.core.collections.seq/first pairs)]
              (recur (ec.core.collections.seq/rest pairs)
                     (maps/put (metadata-key (ec.core.collections.tuple/element-at-1 1 pair)) (ec.core.collections.tuple/element-at-1 2 pair) acc)))))
      :else (syntax-error "metadata must be a Symbol, Keyword, String or Map"))))

(defn- attach-meta
  "Merge metadata map `m` onto `target`, mirroring reader.ex's attach_meta. A
   target already wrapped `{:meta, form, existing}` (a positioned list, or a
   previous `^` in a stack like `^:a ^:b x`) merges the maps; anything else gets
   a fresh `{:meta, target, m}` wrapper. So `^` metadata rides in the SAME
   {:meta …} channel as source position, and the compiler's `name-author-meta`
   splits author keys from :line/:col/:file downstream."
  [target m]
  (if (and (ec.core.types/tuple? target) (ec.core.compare/= :meta (ec.core.collections.tuple/element-at-1 1 target)))
    (meta-node (ec.core.collections.tuple/element-at-1 2 target) (maps/merge (ec.core.collections.tuple/element-at-1 3 target) m))
    (meta-node target m)))

(defn- read-meta
  "Read a `^metadata target` form and return `{wrapped-target remaining pos' state}`.

   The `^` reader macro attaches metadata to the form after it — `^{:ret int}
   double` tags the symbol `double`, `^:private x` tags `x`. Unlike read-all
   (which deep-unwraps everything), read-string KEEPS this metadata: it is
   author data the compiler reads off a def/defn name (`name-author-meta`) to
   build the var's metadata map and to feed the type checker. So read the spec,
   read the target, and return the target wrapped `{:meta, target, spec-map}` —
   exactly as reader.ex's meta_form does. First skip whitespace, read the spec
   form, skip whitespace again, then read the target."
  [chars in-fn? pos0 state]
  (let [s (skip-pos chars (prefix-pos pos0 1))
        after-caret (ec.core.collections.tuple/element-at-1 1 s)]
    (if (ec.core.compare/= after-caret ())
      (syntax-error "^ with no following metadata")
      (let [spec-input (when state (assoc state :symbol-spans false))
            sr (read-form after-caret in-fn? (ec.core.collections.tuple/element-at-1 2 s) spec-input)
            spec (ec.core.collections.tuple/element-at-1 1 sr)
            spec-state (ec.core.collections.tuple/element-at-1 4 sr)
            s2 (skip-pos (ec.core.collections.tuple/element-at-1 2 sr) (ec.core.collections.tuple/element-at-1 3 sr))
            remaining (ec.core.collections.tuple/element-at-1 1 s2)]
        (if (ec.core.compare/= remaining ())
          (syntax-error "^ metadata with no target form")
          (let [target-input (when spec-state (assoc spec-state :symbol-spans (:symbol-spans state)))
                tr (read-form remaining in-fn? (ec.core.collections.tuple/element-at-1 2 s2) target-input)]
            (tuple4 (attach-meta (ec.core.collections.tuple/element-at-1 1 tr) (metadata-spec spec))
                    (ec.core.collections.tuple/element-at-1 2 tr) (ec.core.collections.tuple/element-at-1 3 tr) (ec.core.collections.tuple/element-at-1 4 tr))))))))

(defn- opener-for
  "The opener that `closer` closes, so a diagnostic can name the delimiter a
   human forgot instead of only the one that was expected."
  [closer]
  (cond (ec.core.compare/= closer 41) 40 (ec.core.compare/= closer 93) 91 :else 123))

(defn- splice-marker?
  "True when `form` is the {:reader-splice items} sentinel from a #?@ branch."
  [form]
  (and (ec.core.types/tuple? form)
       (ec.core.compare/= :reader-splice (ec.core.collections.tuple/element-at-1 1 form))))

(defn- read-until
  "Read forms until codepoint `closer` and return `{items remaining-source pos' state}`,
   raising when the collection is unterminated. `pos` is the position of the
   first char after the opener; the returned pos' is the position just past the
   consumed `closer`. Child positions thread through directly (no re-walk), so
   the whole descent stays linear in the source length. `open-pos` is the
   position of the OPENER — the `(` — so an unterminated collection can name the
   delimiter a human forgot, and not only the end of the file."
  [chars closer in-fn? pos open-pos state]
  (let [s0 (skip-pos chars pos)]
    (loop [remaining (ec.core.collections.tuple/element-at-1 1 s0) rpos (ec.core.collections.tuple/element-at-1 2 s0) acc () span-state state]
      (if (ec.core.compare/= remaining ())
        (syntax-fail :unterminated-collection
                     (str "unterminated collection, expected " (chars->string (list closer))
                          " — the " (chars->string (list (opener-for closer))) " opened here is never closed")
                     open-pos
                     (merge {:expected (chars->string (list closer))}
                            (diag/caret (diag/from-pos open-pos))))
        (let [c (ec.core.collections.seq/first remaining)]
          (cond
            (ec.core.compare/= c closer)
              (tuple4 (lists/reverse acc) (ec.core.collections.seq/rest remaining) (advance-pos rpos closer) span-state)
            ; A closer that is NOT the one this collection needs: `[1 2)`. The
            ; expected delimiter is known HERE (it is `closer`), so this is the one
            ; place that can say which delimiter the `)` should have been — the
            ; generic "unexpected )" in `read-form` cannot, because by then the
            ; opener it belonged to is out of scope.
            (or (ec.core.compare/= c 41) (ec.core.compare/= c 93) (ec.core.compare/= c 125))
              (syntax-fail :mismatched-closer
                           (str "unexpected " (chars->string (list c))
                                " — expected " (chars->string (list closer))
                                " to close the " (chars->string (list (opener-for closer)))
                                " opened at " (diag/loc (diag/from-pos open-pos)))
                           rpos
                           (merge {:expected (chars->string (list closer))
                                   :closer (chars->string (list c))}
                                  (diag/named :opened-at (diag/from-pos open-pos))
                                  (diag/caret (diag/from-pos rpos))))
            :else
              (let [r (read-form remaining in-fn? rpos span-state)
                    form (ec.core.collections.tuple/element-at-1 1 r)
                    s (skip-pos (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r))
                    next (ec.core.collections.tuple/element-at-1 1 s)
                    npos (ec.core.collections.tuple/element-at-1 2 s)
                    next-state (ec.core.collections.tuple/element-at-1 4 r)]
                (cond
                  ; #_ discard: contributes nothing.
                  (ec.core.compare/= form :reader-discard) (recur next npos acc next-state)
                  ; #?@ splice: spread the selected collection's items into acc.
                  ; acc is a prepending stack, so the items join it reversed.
                  (splice-marker? form)
                    (recur next npos (lists/reverse (ec.core.collections.tuple/element-at-1 2 form) acc) next-state)
                  :else (recur next npos (push form acc) next-state)))))))))

(defn- fn-arg-index
  "Return the positive position named by `%` or `%N`, `:rest` for `%&`, and nil for an ordinary symbol name."
  [name]
  (cond
    (ec.core.compare/= name "%") 1
    (ec.core.compare/= name "%&") :rest
    (and (> (count name) 1) (= "%" (subs name 0 1)))
      (let [digits (ec.data.bytes/to-list (subs name 1)) value (whole-number digits)]
        (when (and (ec.core.types/integer? value) (ec.core.compare/>= value 1)) value))
    :else nil))

(defn- rewrite-fn-seq
  "Rewrite anonymous-function arguments throughout the proper list `items` and
   return `{rewritten-items max-position has-rest}`."
  [items max-position has-rest]
  (loop [remaining items rewritten () maximum max-position rest? has-rest]
    (if (ec.core.compare/= remaining ())
      (tuple3 (lists/reverse rewritten) maximum rest?)
      (let [r (rewrite-fn-arg (ec.core.collections.seq/first remaining) maximum rest?)]
        (recur (ec.core.collections.seq/rest remaining) (push (ec.core.collections.tuple/element-at-1 1 r) rewritten)
               (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r))))))

(defn- flatten-pairs
  "The map node's key/value pairs as one flat proper list `k1 v1 k2 v2 …`."
  [pairs]
  (loop [xs pairs acc ()]
    (if (ec.core.compare/= xs ())
      (lists/reverse acc)
      (let [pair (ec.core.collections.seq/first xs)]
        (recur (ec.core.collections.seq/rest xs) (push (ec.core.collections.tuple/element-at-1 2 pair) (push (ec.core.collections.tuple/element-at-1 1 pair) acc)))))))

(defn- rewrite-fn-arg
  "Rewrite `%`, `%N`, and `%&` within one reader tree and return `{form max-position has-rest}`."
  [form max-position has-rest]
  (if (ec.core.types/tuple? form)
    (let [tag (ec.core.collections.tuple/element-at-1 1 form)]
      (cond
        ; A POSITION wrapper (every list node carries one since positions
        ; landed) must NOT hide the subtree from the rewrite: `%` inside a
        ; nested plain (fn …) still belongs to the literal, wrapper or not —
        ; the same clause reader.ex's rewrite_fn_arg has. Rewrite inside and
        ; re-wrap with the SAME metadata so the rewritten % keeps its source
        ; position.
        (ec.core.compare/= tag :meta)
          (let [r (rewrite-fn-arg (ec.core.collections.tuple/element-at-1 2 form) max-position has-rest)]
            (tuple3 (meta-node (ec.core.collections.tuple/element-at-1 1 r) (ec.core.collections.tuple/element-at-1 3 form)) (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r)))
        (ec.core.compare/= tag :symbol)
          (let [index (fn-arg-index (ec.core.collections.tuple/element-at-1 2 form))]
            (cond
              (ec.core.compare/= index :rest) (tuple3 (symbol-node "rest__") max-position true)
              (ec.core.types/integer? index) (tuple3 (symbol-node (str "p" index "__")) (max max-position index) has-rest)
              :else (tuple3 form max-position has-rest)))
        (or (ec.core.compare/= tag :list) (ec.core.compare/= tag :vector))
          (let [r (rewrite-fn-seq (ec.core.collections.tuple/element-at-1 2 form) max-position has-rest)]
            (tuple3 (node tag (ec.core.collections.tuple/element-at-1 1 r)) (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r)))
        (ec.core.compare/= tag :map)
          (let [r (rewrite-fn-seq (flatten-pairs (ec.core.collections.tuple/element-at-1 2 form)) max-position has-rest)]
            (tuple3 (node :map (pair-items (ec.core.collections.tuple/element-at-1 1 r))) (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r)))
        :else (tuple3 form max-position has-rest)))
    (tuple3 form max-position has-rest)))

(defn- positional-params
  "Build symbol nodes named `p1__` through `pN__` for anonymous-function positional arguments."
  [n]
  (loop [i n acc ()]
    (if (ec.core.compare/< i 1)
      acc
      (recur (ec.core.numbers/- i 1) (push (symbol-node (str "p" i "__")) acc)))))

(defn- desugar-fn
  "Turn anonymous-function body `items` into the bare `(fn [params] (body-items...))` reader tree."
  [items]
  (let [r (rewrite-fn-seq items 0 false)
        positional (positional-params (ec.core.collections.tuple/element-at-1 2 r))
        ; Both inputs are already concrete node lists. Assemble them directly:
        ; syntax construction must not invoke a mutable Core/list callable or
        ; allocate and force a lazy sequence just to recover the same list.
        params (if (ec.core.collections.tuple/element-at-1 3 r)
                 (lists/append positional (list (symbol-node "&") (symbol-node "rest__")))
                 positional)]
    (node :list
      (list (symbol-node "fn")
            (node :vector params)
            (node :list (ec.core.collections.tuple/element-at-1 1 r))))))

; The platform feature this reader answers to. Matches the Elixir reader's
; @conditional_feature: beam-lisp reads `.cljc` sources, so it presents as
; `:clj` (plus `:default` as the last-resort branch).
; Immutable compiler-owned datum; public compatibility Var below remains mutable.
(defn- kernel-CONDITIONAL-FEATURE-literal [] (quote "clj"))

(def ^:private CONDITIONAL-FEATURE (kernel-CONDITIONAL-FEATURE-literal))

(defn- feature-selected?
  "True when a reader-conditional feature keyword name is one this platform takes."
  [feat]
  (or (ec.core.compare/= feat (kernel-CONDITIONAL-FEATURE-literal)) (ec.core.compare/= feat "default")))

(defn- select-conditional
  "Walk `feat expr feat expr …` reader nodes; return the expr of the first
   feature this platform takes, or `:reader-discard` when no branch matches.

   `:default` is last-resort. A conditional with NO matching branch reads as
   NOTHING, exactly as Clojure does — `[1 #?(:cljs :x) 2]` is `[1 2]` on the JVM
   — and `.cljc` sources lean on that: a library skips its cljs require and its
   cljs implementation this way, without an `:default` to catch it. Raising here
   made every such file unreadable, which is a far larger surface than the one
   branch it refused.

   An ODD number of forms still raises: that is a malformed conditional, not a
   platform decision."
  [items]
  (cond
    (ec.core.compare/= items ()) :reader-discard
    (ec.core.compare/= (ec.core.collections.seq/rest items) ())
      ; A dangling feature with no expr. Malformed only when it is the feature
      ; WE would take — the JVM reader errors on `[#?(:clj)]` ("read-cond
      ; requires an even number of forms") but reads `[#?(:cljs)]` as nothing,
      ; where there is simply no branch to take. Verified against both).
      (let [feat (ec.core.collections.seq/first items)]
        (if (and (keyword-node? feat) (feature-selected? (ec.core.collections.tuple/element-at-1 2 feat)))
          (syntax-error "reader conditional has an odd number of forms")
          :reader-discard))
    :else
      (let [feat (ec.core.collections.seq/first items)]
        (cond
          (not (keyword-node? feat)) (syntax-error "reader conditional feature must be a keyword")
          (feature-selected? (ec.core.collections.tuple/element-at-1 2 feat)) (ec.core.collections.seq/first (ec.core.collections.seq/rest items))
          :else (recur (ec.core.collections.seq/rest (ec.core.collections.seq/rest items)))))))

(defn- splice-marker
  "Turn the selected `#?@` branch (which must be a collection node) into a
   `{:reader-splice items}` marker that `read-until` spreads into its
   surrounding sequence."
  [form]
  (let [t (when (ec.core.types/tuple? form) (ec.core.collections.tuple/element-at-1 1 form))]
    (if (or (ec.core.compare/= t :vector) (ec.core.compare/= t :list) (ec.core.compare/= t :set))
      ; An Erlang tuple sentinel {:reader-splice items} — NOT a bl vector
      ; [:reader-splice …], which would be a %BeamLisp.Vector and collide with a
      ; real vector node. `read-until` detects it by is_tuple + head.
      (tuple2 :reader-splice (ec.core.collections.tuple/element-at-1 2 form))
      (syntax-error "reader conditional splicing requires a collection"))))

(defn- read-reader-conditional
  "Read a `#?(…)` or `#?@(…)` form from `chars` (positioned just after the
   `?`), returning `{form-or-marker remaining-source pos' state}`. `pos` is the
   position of the char after the `?` (i.e. the `@` or `(`)."
  [chars in-fn? pos state]
  (cond
    (and (ec.core.compare/not= chars ()) (ec.core.compare/= 64 (ec.core.collections.seq/first chars)))
      (let [s (skip-pos (ec.core.collections.seq/rest chars) (advance-pos pos 64))
            after-at (ec.core.collections.tuple/element-at-1 1 s)
            apos (ec.core.collections.tuple/element-at-1 2 s)]
        (if (and (ec.core.compare/not= after-at ()) (ec.core.compare/= 40 (ec.core.collections.seq/first after-at)))
          (let [r (read-until (ec.core.collections.seq/rest after-at) 41 in-fn? (advance-pos apos 40) apos state)
                selected (select-conditional (ec.core.collections.tuple/element-at-1 1 r))]
            ; a skipped `#?@` splices NOTHING — `:reader-discard` is the same
            ; sentinel `#_` yields, so the surrounding collection drops it.
            (tuple4 (if (ec.core.compare/= selected :reader-discard) :reader-discard (splice-marker selected))
                    (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) (ec.core.collections.tuple/element-at-1 4 r)))
          (syntax-error "reader conditional must be #?( ... ) or #?@( ... )")))
    (and (ec.core.compare/not= chars ()) (ec.core.compare/= 40 (ec.core.collections.seq/first chars)))
      (let [r (read-until (ec.core.collections.seq/rest chars) 41 in-fn? (advance-pos pos 40) pos state)]
        (tuple4 (select-conditional (ec.core.collections.tuple/element-at-1 1 r)) (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) (ec.core.collections.tuple/element-at-1 4 r)))
    :else (syntax-error "reader conditional must be #?( ... ) or #?@( ... )")))

(defn- data-reader-fn
  "The reader-fn symbol node registered for tag string `tag`, or nil.

   Reads the SAME registry the Elixir reader consults — `priv/data-readers.bl`
   seeds `#d`/`#time` into it at boot, and a program may add more with
   `(data-reader! …)`. A hit is `{:ok {:symbol name}}`; a miss is `:error`."
  [tag]
  (let [r (BeamLisp.Ns.Rt/data_reader tag)]
    (when (and (ec.core.types/tuple? r) (ec.core.compare/= :ok (ec.core.collections.tuple/element-at-1 1 r))) (ec.core.collections.tuple/element-at-1 2 r))))

(defn- read-tag
  "Read a hash-dispatch that is a data-reader tag, a record literal, or a bare
   hash-symbol, and return `{form remaining pos' state}`.

   A REGISTERED tag wins first: it wraps the following collection or string as
   a call to its reader-fn, mirroring Clojure data-readers and the Elixir
   reader. With no registered tag, a following brace makes it a record literal;
   anything else is a bare hash-symbol (the trailing-hash gensym-marker path)."
  [chars in-fn? pos0 pos-after-hash state]
  (let [t (take-token chars)
        token (ec.core.collections.tuple/element-at-1 1 t)
        after (ec.core.collections.tuple/element-at-1 2 t)
        tag (chars->string token)
        fn-sym (data-reader-fn tag)
        ; position of the char after the tag token (the `[`/`{`/`"` payload)
        tok-pos (advance-cols pos-after-hash (ec.core.collections.tuple/element-at-1 3 t))]
    (cond
      (ec.core.compare/= tag "js")
        (let [s (skip-pos after tok-pos)
              payload (ec.core.collections.tuple/element-at-1 1 s)]
          (when (ec.core.compare/= payload ()) (syntax-error "#js requires a map or vector"))
          (let [r (read-form payload in-fn? (ec.core.collections.tuple/element-at-1 2 s) state)
                form (ec.core.collections.tuple/element-at-1 1 r)
                ftag (rn/node-tag (rn/node-form form))]
            (when-not (or (ec.core.compare/= ftag :map) (ec.core.compare/= ftag :vector))
              (syntax-error "#js requires a map or vector"))
            (tuple4 (wrap-list-pos (node :list (list (node :symbol "js/native") form)) pos0)
                    (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) (ec.core.collections.tuple/element-at-1 4 r))))
      (ec.core.compare/not= fn-sym nil)
        (cond
          (ec.core.compare/= after ()) (syntax-error (str "#" tag " with no following form"))
          (let [c (ec.core.collections.seq/first after)] (or (ec.core.compare/= c 91) (ec.core.compare/= c 123) (ec.core.compare/= c 34)))
            ; reader.ex QUIRK, matched for parity: wrap_data_reader reads the
            ; payload with the `#` position (pos0), not the position after the
            ; tag — so the payload's inner columns AND the returned pos undercount
            ; by the tag length + 1. A single `#time"…"` still matches (its own
            ; wrapper is at pos0), but the sibling after it inherits the short
            ; column. Preserve that line/column attribution while using the actual
            ; payload offset: codepoint spans must still account for the tag.
            (let [r (read-form after in-fn? (make-pos (pos-line pos0) (pos-col pos0) (pos-file pos0) (pos-offset tok-pos)) state)]
              ; A data-reader call is a list; reader.ex positions it at the `#`.
              (tuple4 (wrap-list-pos (node :list (list fn-sym (ec.core.collections.tuple/element-at-1 1 r))) pos0)
                      (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) (ec.core.collections.tuple/element-at-1 4 r)))
          :else (syntax-error (str "#" tag " expects a collection or a string")))
      (and (ec.core.compare/not= after ()) (ec.core.compare/= 123 (ec.core.collections.seq/first after)))
        ; reader.ex QUIRK, matched for parity: record_or_bare reads the `{…}` via
        ; map_form(map_rest, pos0) — map_rest is already PAST the `{`, and the
        ; position stays at the `#` (pos0). So the `{` is consumed WITHOUT
        ; advancing the column, and the map contents thread from pos0. Reading it
        ; through read-form instead would advance over the `{` (pos0+1) and leave
        ; the returned pos — hence the next sibling's column — one too high. Read
        ; the contents directly from (rest after), preserving pos0's
        ; line/column while advancing the absolute offset past the tag and brace.
        (let [r (read-until (ec.core.collections.seq/rest after) 125 in-fn?
                            (make-pos (pos-line pos0) (pos-col pos0) (pos-file pos0) (ec.core.numbers/+ (pos-offset tok-pos) 1))
                            (make-pos (pos-line pos0) (pos-col pos0) (pos-file pos0) (pos-offset tok-pos)) state)
              kvs (pair-items (ec.core.collections.tuple/element-at-1 1 r))]
          ; A record literal is NOT wrapped by reader.ex — stays bare.
          (tuple4 (tuple3 :record tag kvs) (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) (ec.core.collections.tuple/element-at-1 4 r)))
      :else (tuple4 (classify (push 35 token)) after tok-pos state))))

(defn- read-raw-tag
  "Read `#tag|…|` when `tag` is REGISTERED, else nil so the caller reads the form
   exactly as it always did.

   The payload is a RAW body: the opener's pipe count is the closer's and nothing
   inside it is interpreted (see read-raw-string-body). Only a registered tag can
   reach a body, so an UNREGISTERED `#a|b` still reads as the single symbol
   `#a|b` — nothing that reads today reads differently."
  [chars pos0 pos-after-hash state]
  (let [raw (split-tag-at-pipes chars)
        fn-sym (when raw (data-reader-fn (chars->string (ec.core.collections.tuple/element-at-1 1 raw))))]
    (when fn-sym
      (let [pipes (ec.core.collections.tuple/element-at-1 2 raw)
            ; the body starts just past the tag and its pipe run — no newline.
            content-pos (advance-cols pos-after-hash (ec.core.numbers/+ (ec.core.collections.tuple/element-at-1 3 raw) pipes))
            b (read-raw-string-body (ec.core.collections.tuple/element-at-1 4 raw) pipes content-pos pos0)]
        ; A data-reader call is a list; it is positioned at the `#`, like the
        ; collection and string payloads of a registered tag.
        (tuple4 (wrap-list-pos (node :list (list fn-sym (ec.core.collections.tuple/element-at-1 1 b))) pos0)
                (ec.core.collections.tuple/element-at-1 2 b) (ec.core.collections.tuple/element-at-1 3 b) state)))))

(defn- with-state
  "A three-part step result `{value rest pos}` as the four-part `{value rest pos state}`."
  [r state]
  (tuple4 (ec.core.collections.tuple/element-at-1 1 r) (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) state))

(defn- read-dispatch
  "Read a hash-prefixed reader form and return `{form remaining-source pos' state}`,
   including sets, discards, and anonymous functions. `pos0` is the position of
   the `#`; `chars` starts just after it."
  [chars in-fn? pos0 state]
  (let [after-hash (advance-pos pos0 35)]
    (if (ec.core.compare/= chars ())
      (tuple4 (symbol-node "#") chars after-hash state)
      (let [c (ec.core.collections.seq/first chars)]
        (cond
          (ec.core.compare/= c 40)
            (if in-fn?
              (syntax-error "nested #() fn literals are not allowed")
              ; reader.ex QUIRK, matched for parity: its `#(...)` handler feeds the
              ; body collection a position still at the `#` (pos0) while the char
              ; stream is already past `#(`. That 2-column undercount threads through
              ; the body AND into the returned pos, so the NEXT sibling after a
              ; fn-literal is 2 short. Passing pos0 (not the advanced position)
              ; preserves that column quirk; the independent offset counts `#(`.
              ; The fn's own wrapper is still positioned at pos0.
              (let [r (read-until (ec.core.collections.seq/rest chars) 41 true (prefix-pos pos0 2) pos0 state)]
                ; #() desugars to an (fn …) list; reader.ex positions it at the `#`.
                (tuple4 (wrap-list-pos (desugar-fn (ec.core.collections.tuple/element-at-1 1 r)) pos0)
                        (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) (ec.core.collections.tuple/element-at-1 4 r))))
          (ec.core.compare/= c 123)
            (let [r (read-until (ec.core.collections.seq/rest chars) 125 in-fn? (advance-pos after-hash 123) after-hash state)]
              ; A set is NOT wrapped by reader.ex — stays bare.
              (tuple4 (node :set (ec.core.collections.tuple/element-at-1 1 r)) (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) (ec.core.collections.tuple/element-at-1 4 r)))
          (ec.core.compare/= c 95)
            ; `#_` discards the next FORM. A stacked `#_ #_ a b` discards two forms:
            ; the inner `#_ a` yields :reader-discard (nothing), so this `#_` still
            ; owes a real form — keep reading until one non-discard form is consumed.
            ; Reading only once left `b` alive (`[1 #_ #_ 2 3 4]` → [1 3 4] not [1 4]).
            (let [s0 (skip-pos (ec.core.collections.seq/rest chars) (advance-pos after-hash 95))]
              (loop [remaining (ec.core.collections.tuple/element-at-1 1 s0) rpos (ec.core.collections.tuple/element-at-1 2 s0) span-state state]
                (if (ec.core.compare/= remaining ())
                  (syntax-error "#_ must be followed by a form")
                  (let [r (read-form remaining in-fn? rpos span-state)]
                    (if (ec.core.compare/= (ec.core.collections.tuple/element-at-1 1 r) :reader-discard)
                      (let [s (skip-pos (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r))]
                        (recur (ec.core.collections.tuple/element-at-1 1 s) (ec.core.collections.tuple/element-at-1 2 s) (ec.core.collections.tuple/element-at-1 4 r)))
                      (tuple4 :reader-discard (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) (ec.core.collections.tuple/element-at-1 4 r)))))))
          (ec.core.compare/= c 63)
            ; Clojure's `#` dispatch skips whitespace/commas/comments between the
            ; dispatch token and its payload, so `#? (` and `#?@ (` read exactly like
            ; `#?(` and `#?@(` — verified against the JVM reader, which accepts both
            ; and rejects `# (` ("Reader tag must be a symbol") and `# {`.
            (let [s (skip-pos (ec.core.collections.seq/rest chars) (advance-pos after-hash 63))]
              (read-reader-conditional (ec.core.collections.tuple/element-at-1 1 s) in-fn? (ec.core.collections.tuple/element-at-1 2 s) state))
          (ec.core.compare/= c 39)
            ; `#'x` is the var-quote: it reads to `(var x)`. `var` resolves the
            ; (possibly aliased, possibly bare) symbol to its var handle so
            ; `alter-var-root`, `with-bindings` and friends can name a var by value.
            (wrap-prefix (ec.core.collections.seq/rest chars) "var" in-fn? (advance-pos after-hash 39) 0 state)
          (ec.core.compare/= c 34)
            ; `#"…"` — a regex literal: `(clojure.re/re-pattern "<verbatim body>")`.
            (let [b (read-regex-body (ec.core.collections.seq/rest chars) (advance-pos after-hash 34) pos0)
                  fpos (ec.core.collections.tuple/element-at-1 3 b)]
              (tuple4 (wrap-list-pos (node :list (list (symbol-node "clojure.re/re-pattern") (ec.core.collections.tuple/element-at-1 1 b))) pos0 fpos)
                      (ec.core.collections.tuple/element-at-1 2 b) fpos state))
          (ec.core.compare/= c 124)
            ; `#|…|` — a RAW string, no tag: the opening pipe run sets both the body's
            ; extent and the closer's width. See read-raw-string-body.
            (let [p (pipe-run chars)
                  pipes (ec.core.collections.tuple/element-at-1 1 p)]
              (with-state (read-raw-string-body (ec.core.collections.tuple/element-at-1 2 p) pipes (advance-cols after-hash pipes) pos0) state))
          :else
            ; Not a dispatch character: a data-reader tag, a record literal, or a bare
            ; hash-symbol. A registered tag followed immediately by pipes is the raw
            ; form `#tag|…|`; anything else falls through to read-tag untouched.
            (let [raw (read-raw-tag chars pos0 after-hash state)]
              (if (ec.core.compare/not= raw nil) raw (read-tag chars in-fn? pos0 after-hash state))))))))

(defn- read-atom
  "Read one delimiter-bounded atom from `chars` and return `{value remaining pos' state}`.
   A scalar/symbol/keyword is never wrapped, so only the position is advanced
   over the token consumed."
  [chars pos state]
  (let [n (token-length chars false)]
    (if (ec.core.compare/= n 0)
      (syntax-fail :unexpected-character (str "unexpected character " (ec.core.collections.seq/first chars)) pos (diag/caret (diag/from-pos pos)))
      (let [parts (lists/split n chars)]
        (tuple4 (classify (ec.core.collections.tuple/element-at-1 1 parts) pos) (ec.core.collections.tuple/element-at-1 2 parts) (advance-cols pos n) state)))))

(defn- source-kind
  "The physical reader spelling, not a synthetic AST expansion. Only the
   opt-in source span entry asks this question. Unproved expansions stay explicit
   facts; the rewriter admits or refuses them according to their data/code context."
  [chars pos]
  (let [head (ec.core.collections.seq/first chars)
        tail (ec.core.collections.seq/rest chars)
        next (if (ec.core.compare/= tail ()) nil (ec.core.collections.seq/first tail))]
    (cond
      (ec.core.compare/= head 40) :list (ec.core.compare/= head 91) :vector (ec.core.compare/= head 123) :map
      (ec.core.compare/= head 39) :quote (ec.core.compare/= head 96) :syntax-quote
      (ec.core.compare/= head 126) (if (ec.core.compare/= next 64) :unquote-splicing :unquote)
      (ec.core.compare/= head 64) :deref (ec.core.compare/= head 94) :metadata (ec.core.compare/= head 34) :string
      (ec.core.compare/= head 35) (cond (ec.core.compare/= next 40) :anonymous (ec.core.compare/= next 123) :set
                                 (ec.core.compare/= next 95) :discard (ec.core.compare/= next 34) :regex
                                 (ec.core.compare/= next 124) :string
                                 :else :unsupported)
      :else :atom)))

(defn- unexpected-closer [pos closer]
  (syntax-fail :unexpected-closer (str "unexpected " closer " — nothing is open that it could close") pos
               (merge {:closer closer} (diag/caret (diag/from-pos pos)))))

(defn- read-form-core
  "Read one form from a non-empty source charlist and return
   `{reader-node remaining-source pos' state}`. `pos` is the position of
   `chars`'s first character; the returned pos' is the position of the head of
   the source left unconsumed. Only LIST forms are wrapped with their position
   (via the collection/prefix/dispatch helpers); every other shape stays bare,
   matching the Elixir answer key."
  [chars in-fn? pos state]
  (let [head (ec.core.collections.seq/first chars)
        tail (ec.core.collections.seq/rest chars)]
    (cond
      (ec.core.compare/= head 40)
        (let [r (read-until tail 41 in-fn? (advance-pos pos head) pos state)
              fpos (ec.core.collections.tuple/element-at-1 3 r)]
          (tuple4 (wrap-list-pos (node :list (ec.core.collections.tuple/element-at-1 1 r)) pos fpos) (ec.core.collections.tuple/element-at-1 2 r) fpos (ec.core.collections.tuple/element-at-1 4 r)))
      (ec.core.compare/= head 91)
        (let [r (read-until tail 93 in-fn? (advance-pos pos head) pos state)]
          (tuple4 (node :vector (ec.core.collections.tuple/element-at-1 1 r)) (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) (ec.core.collections.tuple/element-at-1 4 r)))
      (ec.core.compare/= head 123)
        (let [r (read-until tail 125 in-fn? (advance-pos pos head) pos state)]
          (tuple4 (node :map (pair-items (ec.core.collections.tuple/element-at-1 1 r))) (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) (ec.core.collections.tuple/element-at-1 4 r)))
      (ec.core.compare/= head 34) (read-string-body tail (advance-pos pos head) pos state)
      (ec.core.compare/= head 41) (unexpected-closer pos ")")
      (ec.core.compare/= head 93) (unexpected-closer pos "]")
      (ec.core.compare/= head 125) (unexpected-closer pos "}")
      (ec.core.compare/= head 39) (wrap-prefix tail "quote" in-fn? pos 1 state)
      (ec.core.compare/= head 96) (wrap-prefix tail "syntax-quote" in-fn? pos 1 state)
      (ec.core.compare/= head 126)
        (if (and (ec.core.compare/not= tail ()) (ec.core.compare/= 64 (ec.core.collections.seq/first tail)))
          (wrap-prefix (ec.core.collections.seq/rest tail) "unquote-splicing" in-fn? pos 2 state)
          (wrap-prefix tail "unquote" in-fn? pos 1 state))
      (ec.core.compare/= head 64) (wrap-prefix tail "deref" in-fn? pos 1 state)
      (ec.core.compare/= head 35) (read-dispatch tail in-fn? pos state)
      (ec.core.compare/= head 94) (read-meta tail in-fn? pos state)
      (and (ec.core.compare/= head 58) (ec.core.compare/not= tail ()) (ec.core.compare/= 34 (ec.core.collections.seq/first tail)))
        (let [tpos (advance-pos pos head)
              r (read-string-body (ec.core.collections.seq/rest tail) (advance-pos tpos 34) tpos state)]
          (tuple4 (node :keyword (ec.core.collections.tuple/element-at-1 1 r)) (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r) state))
      :else (read-atom chars pos state))))

(defn- read-form
  ([chars in-fn? pos] (read-form chars in-fn? pos nil))
  ([chars in-fn? pos state]
   (if (ec.core.compare/= state nil)
     (read-form-core chars in-fn? pos nil)
     (let [record-events? (not (:symbol-spans state))
           kind (when record-events? (source-kind chars pos))
           result (read-form-core chars in-fn? pos state)
           form (ec.core.collections.tuple/element-at-1 1 result)
           after (ec.core.collections.tuple/element-at-1 2 result)
           end (ec.core.collections.tuple/element-at-1 3 result)
           next-state (ec.core.collections.tuple/element-at-1 4 result)
           _ (when-not (and (map? next-state) (contains? next-state :source-spans))
               (syntax-fail :inexact-source-span "reader lost its physical source state" pos {}))
           bare (rn/node-form form) tag (rn/node-tag bare)
           ;; Contextual tools need the physical identifier token, not its
           ;; enclosing list. Keep an existing target span under ^metadata.
           form (if (and (:symbol-spans next-state) (ec.core.compare/= :symbol tag)
                         (nil? (:offset (rn/node-pos form))))
                  (meta-node bare (merge (rn/node-pos form) (pos-meta-span pos end))) form)]
       (if record-events?
         (let [first-child (when (ec.core.compare/= tag :list) (rn/node-form (first (rn/node-items bare))))
               event {:start (pos-offset pos) :end (pos-offset end) :kind kind
                      :tag tag :name (when (or (ec.core.compare/= tag :symbol) (ec.core.compare/= tag :keyword)) (rn/node-name bare))
                      :head (when (ec.core.compare/= :symbol (rn/node-tag first-child)) (rn/node-name first-child))
                      :keyword-head (when (ec.core.compare/= :keyword (rn/node-tag first-child)) (rn/node-name first-child))}]
           (tuple4 form after end (assoc next-state :source-spans (cons event (:source-spans next-state)))))
         (tuple4 form after end next-state))))))

(defn- unwrap-deep
  "Strip every {:meta node pos} source-position wrapper, top-level and nested,
   so a position-free caller sees the bare reader shapes it always matched on.
   This is reader.ex's `unwrap_deep`, ported: `read-all` returns these bare
   trees, while `read-string` keeps the wrappers for the compiler."
  [form]
  (if (ec.core.types/tuple? form)
    (let [tag (ec.core.collections.tuple/element-at-1 1 form)]
      (cond
        (ec.core.compare/= tag :meta) (unwrap-deep (ec.core.collections.tuple/element-at-1 2 form))
        (or (ec.core.compare/= tag :list) (ec.core.compare/= tag :vector) (ec.core.compare/= tag :set))
          (node tag (Enum/map (ec.core.collections.tuple/element-at-1 2 form) (fn [item] (unwrap-deep item))))
        (ec.core.compare/= tag :map)
          (node :map (Enum/map (ec.core.collections.tuple/element-at-1 2 form)
                               (fn [pair]
                                 (tuple2 (unwrap-deep (ec.core.collections.tuple/element-at-1 1 pair))
                                         (unwrap-deep (ec.core.collections.tuple/element-at-1 2 pair))))))
        (ec.core.compare/= tag :record)
          (tuple3 :record (ec.core.collections.tuple/element-at-1 2 form)
                  (Enum/map (ec.core.collections.tuple/element-at-1 3 form)
                            (fn [pair]
                              (tuple2 (unwrap-deep (ec.core.collections.tuple/element-at-1 1 pair))
                                      (unwrap-deep (ec.core.collections.tuple/element-at-1 2 pair))))))
        :else form))
    form))

(defn stream
  "A reader VALUE: {:src :chars :pos}. The streaming entry, and the seam a
   harness wants — `read-next` pulls one form at a time, so a REPL, a watcher or
   an agent reading a partial buffer never has to hand the whole source over at
   once, and never has to re-read what it already read.

   It also resets the atom-intern guard's counter, because a stream IS a read
   entry: every other entry reaches the reader through this one."
  [src file]
  (BeamLisp.AtomGuard/reset)
  (let [all (unicode/characters_to_list src)]
    {:src src
     ; `unicode/characters_to_list`, not `binary_to_list`: source text is UTF-8,
     ; so a multi-byte character (an em-dash, an accented letter) must become ONE
     ; codepoint, not several raw bytes — `binary_to_list` would split it into
     ; bytes and a later re-encode would mangle it. The answer key reads with the
     ; codepoint-aware conversion, so this must too.
     :chars all
     ; Retain the historical whole-source cursor field for compatibility.
     ; Token text now slices from its actual start tail, so no reader step
     ; rescans this consumed prefix. Both charlists share their suffix cells.
     :all all
     :pos (make-pos 1 1 file 0)}))

(defn- stream-at [st chars pos] (assoc (assoc st :chars chars) :pos pos))

(defn- next-form
  "The next top-level form from `chars` at `pos`: `{:ok form start start-pos
   rest pos'}` or `{:eof rest pos'}`. A `#_` discard yields nothing, so it is
   skipped; a top-level `#?@` splice has no enclosing collection to splice into
   and is refused (the same rule `read-until` applies inside a collection)."
  [chars pos]
  (let [s (skip-pos chars pos)
        start (ec.core.collections.tuple/element-at-1 1 s)
        spos (ec.core.collections.tuple/element-at-1 2 s)]
    (if (ec.core.compare/= start ())
      (tuple3 :eof start spos)
      (let [r (read-form-core start false spos nil)
            form (ec.core.collections.tuple/element-at-1 1 r)]
        (cond
          (ec.core.compare/= form :reader-discard) (recur (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r))
          (splice-marker? form)
            (syntax-error "reader conditional splicing (#?@) is only allowed inside a collection")
          :else (ec.core.collections.tuple/from-list (list :ok form start spos (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r))))))))

(defn read-next
  "The next form -> `[:ok form stream']` | `[:eof stream']`.

   A `#_` discard yields nothing, so it is skipped rather than returned; a
   top-level `#?@` splice has no enclosing collection to splice into and is
   refused (the same rule `read-until` applies inside a collection)."
  [st]
  (let [r (next-form (:chars st) (:pos st))]
    (if (ec.core.compare/= :eof (ec.core.collections.tuple/element-at-1 1 r))
      [:eof (stream-at st (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r))]
      [:ok (ec.core.collections.tuple/element-at-1 2 r) (stream-at st (ec.core.collections.tuple/element-at-1 5 r) (ec.core.collections.tuple/element-at-1 6 r))])))

(defn- prefix-chars
  "The first `n` codepoints of `xs` (all of them when it is shorter), cut once."
  [xs n]
  (loop [ys xs k 0]
    (if (or (ec.core.compare/= k n) (ec.core.compare/= ys ()))
      (ec.core.collections.tuple/element-at-1 1 (lists/split k xs))
      (recur (ec.core.collections.seq/rest ys) (ec.core.numbers/+ k 1)))))

(defn read-next-string
  "The next form AND its own source text — comments intact:
   `[:ok form text stream']` | `[:eof stream']`.

   What a trivia-preserving rewriter wants instead of a second pass to rebuild
   line offsets, and what a REPL wants to echo back. Slice from the current
   token's start tail by the codepoint-position delta. Never rescan the consumed
   source prefix; the public forms, text and stream shape stay unchanged."
  [st]
  (let [r (next-form (:chars st) (:pos st))]
    (if (ec.core.compare/= :eof (ec.core.collections.tuple/element-at-1 1 r))
      [:eof (stream-at st (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r))]
      (let [start (ec.core.collections.tuple/element-at-1 3 r)
            off (pos-offset (ec.core.collections.tuple/element-at-1 4 r))
            fpos (ec.core.collections.tuple/element-at-1 6 r)]
        [:ok (ec.core.collections.tuple/element-at-1 2 r)
         (chars->string (prefix-chars start (ec.core.numbers/- (pos-offset fpos) off)))
         (stream-at st (ec.core.collections.tuple/element-at-1 5 r) fpos)]))))

(defn- read-forms*
  "The shared position-threading read loop, a projection of the STREAM: the same
   `next-form` step drives `read-next`, `read-string`, `read-all` and any caller
   that wants forms one at a time, so the incremental and the batch views cannot
   drift apart. Returns the forms WITH their {:meta …} position wrappers intact;
   `read-all` deep-unwraps them, `read-string` returns them directly."
  [src file]
  ; The charlist conversion, the unicode rationale for it, and the atom-guard
  ; reset all live in `stream` — this entry IS the stream, drained. One entry
  ; means the guard's cadence cannot differ between batch and incremental reads.
  (let [st (stream src file)]
    (loop [chars (:chars st) pos (:pos st) forms ()]
      (let [r (next-form chars pos)]
        (if (ec.core.compare/= :ok (ec.core.collections.tuple/element-at-1 1 r))
          (recur (ec.core.collections.tuple/element-at-1 5 r) (ec.core.collections.tuple/element-at-1 6 r) (push (ec.core.collections.tuple/element-at-1 2 r) forms))
          (lists/reverse forms))))))

(defn- read-source* [src file symbol-spans?]
  (let [initial (stream src file) size (ec.core.collections.seq/count (:chars initial))]
   (loop [chars (:chars initial) pos (:pos initial) forms () state {:source-spans (list) :symbol-spans symbol-spans?}]
    (let [s (skip-pos chars pos)
          start (ec.core.collections.tuple/element-at-1 1 s)
          spos (ec.core.collections.tuple/element-at-1 2 s)]
      (if (ec.core.compare/= start ())
        (do (when-not (ec.core.compare/= size (pos-offset spos))
              (syntax-fail :inexact-source-span "reader did not account for every source codepoint" spos {}))
            {:forms (lists/reverse forms) :source-spans (:source-spans state)
             :source-length size :end-offset (pos-offset spos)})
        (let [r (read-form start false spos state)
              form (ec.core.collections.tuple/element-at-1 1 r)]
          (when (splice-marker? form)
            (syntax-error "reader conditional splicing (#?@) is only allowed inside a collection"))
          (recur (ec.core.collections.tuple/element-at-1 2 r) (ec.core.collections.tuple/element-at-1 3 r)
                 (if (ec.core.compare/= form :reader-discard) forms (push form forms))
                 (ec.core.collections.tuple/element-at-1 4 r))))))))

(defn read-source-spans
  "Actual positioned AST plus physical source events, using the shared parser."
  [src file] (read-source* src file false))

(defn read-syntax
  "Contextual tooling entry with exact codepoint spans on physical symbol
   tokens. Generated prefix/shorthand identifiers keep their existing origin.
   Returns positioned forms without collecting physical source events."
  [src file] (:forms (read-source* src file true)))

(defn read
  "The OPTIONS entry — the read as a value: options in, a diagnostic out.

   opts: `{:file path-or-nil, :diagnostics :raise | :collect}`

   `:raise` (the default) — a malformed source RAISES the diagnostic, which is
   what every existing caller and the host edge expect.
   `:collect` — a malformed source is RETURNED: `{:ok forms}` | `{:error diag}`.
   The failure becomes data the caller can act on: a harness renders it, a
   repair pass dispatches on `:kind`/`:opened-at`, an editor underlines
   `:offset`/`:end-offset` — and nothing parses a sentence back into structure.

   The one unreadable-safely case is a failure that is NOT a reader diagnostic
   (the host's atom-table guard, say): it is re-raised untouched, because
   swallowing it would report success.

   A note on the catch: beam-lisp's `catch` binds the runtime's error WRAPPER,
   whose `:original` is the value that was raised (`(catch e (:original e))` is
   the idiom; verified against a raised map). The unwrap here accepts either
   shape, so this works whether the runtime hands back the bare term or the
   wrapper."
  [src opts]
  (let [file (:file opts)]
    (if (= :collect (:diagnostics opts))
      (try {:ok (read-forms* src file)}
           (catch e
             (let [d (if (diag/diag? e) e (:original e))]
               (if (diag/diag? d)
                 {:error d}
                 (ec.core.conditions/error e)))))
      (read-forms* src file))))

(defn read-string
  "Read binary source text `src` into reader-node forms WITH source-position
   {:meta …} wrappers, attributed to `file`. This is the position-bearing entry
   the compiler needs (a diagnostic points at file:line off these wrappers);
   `read-all` is the position-free entry for tools that only want bare shapes."
  [src file]
  (read src {:file file}))

(defn read-all
  "Read binary source text `src` into a list of BARE reader-node forms (source
   positions deep-unwrapped) so compilers and tools can consume its structure.
   Mirrors reader.ex's read_all/1, which also strips positions, so the parity
   suite compares like with like."
  [src]
  ; The parser already produced a concrete list. Keep its projection eager and
  ; invoke the actual reader helper directly, independent of namespace values.
  (Enum/map (read src {:file nil}) (fn [form] (unwrap-deep form))))

; --- Elixir-facing entry points (underscore names) ---
;
; These export from BeamLisp.Ns.Reader under the SAME names the deleted genesis
; facade (lib/beam_lisp/reader.ex) exported, so every host caller reaches the
; self-hosted reader with no name churn and no genesis behind it.

(defn read_string
  "Position-bearing read entry, host name for `read-string`."
  [src file]
  (read-string src file))

(defn read_all
  "Bare-shape read entry, host name for `read-all`."
  [src]
  (read-all src))

(defn read_one
  "Read exactly one form from `src` (bare shape). Raises if the source holds
   zero or more than one form — the single-form entry the data readers use."
  [src]
  (let [forms (read-all src)]
    (cond
      (= 1 (count forms)) (first forms)
      ; the reader's own failure channel: a diagnostic VALUE, which the host edge
      ; renders as its own error type (`BeamLisp.Reader.SyntaxError`).
      (empty? forms) (syntax-error "expected one form, got none")
      :else (syntax-error (str "expected one form, got " (count forms))))))
