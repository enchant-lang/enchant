(ns dev.repl.line-editor
  "Pure line editor behind `ec repl` on a terminal: cursor movement, editing
  and history, modelled on Erlang/OTP's edlin (see
  research/repl-line-editing/iex-analogue.md).

  Data only, no I/O:
    (decode-keys s)        raw terminal input -> vector of key events
                           (:left :right :up :down :home :end :backspace
                            :delete :enter :eof :interrupt, or {:char c})
    (new-state history)    fresh editor state; history is oldest first
    (apply-key state key)  next state; :done becomes :enter / :interrupt / :eof
    (add-history h line)   h plus the trimmed line, unless blank or a repeat
    (render prompt state)  bytes that redraw the current line in place

  Cursor positions count characters, not bytes.")

(def ^:private esc "\u001b")

;; ── decoding ────────────────────────────────────────────────────────────────

(def ^:private control-keys
  {"\u0001" :home      ; Ctrl-A
   "\u0002" :left      ; Ctrl-B
   "\u0003" :interrupt ; Ctrl-C
   "\u0004" :eof       ; Ctrl-D (forward delete on a non-empty line)
   "\u0005" :end       ; Ctrl-E
   "\u0006" :right     ; Ctrl-F
   "\u0008" :backspace ; Ctrl-H
   "\u000e" :down      ; Ctrl-N
   "\u0010" :up        ; Ctrl-P
   "\u007f" :backspace ; DEL, what most terminals send for Backspace
   })

(def ^:private final-keys
  ;; Final byte of `ESC [ x` (CSI) or `ESC O x` (SS3) sequences.
  {"A" :up "B" :down "C" :right "D" :left "H" :home "F" :end})

(def ^:private tilde-keys
  ;; `ESC [ n ~` sequences.
  {"1" :home "7" :home "4" :end "8" :end "3" :delete})

(defn- csi-final?
  "True for a CSI final byte (0x40-0x7e)."
  [c]
  (and (>= (compare c "@") 0) (<= (compare c "~") 0)))

(defn- decode-escape
  "Decode the escape sequence starting at `i` (where cs[i] is ESC).
  Returns [key-or-nil next-index]. An unknown but complete sequence decodes to
  nil, so it is dropped instead of leaking its bytes into the line."
  [cs i]
  (let [n (count cs)
        c1 (get cs (inc i))]
    (cond
      (nil? c1) [nil n]                          ; lone ESC at the end
      (= c1 "O") (let [c2 (get cs (+ i 2))]
                   [(get final-keys c2) (min n (+ i 3))])
      (= c1 "[") (loop [j (+ i 2) params ""]
                   (let [c (get cs j)]
                     (cond
                       (nil? c) [nil n]          ; truncated sequence
                       (csi-final? c)
                       [(if (= c "~") (get tilde-keys params) (get final-keys c)) (inc j)]
                       :else (recur (inc j) (str params c)))))
      :else [nil (+ i 2)])))                     ; Alt-<key>: ignored

(defn decode-keys
  "Turn a chunk of raw terminal input into a vector of key events."
  [s]
  (let [cs (vec s)
        n (count cs)]
    (loop [i 0 out []]
      (if (>= i n)
        out
        (let [c (get cs i)]
          (cond
            (= c esc) (let [[k nxt] (decode-escape cs i)]
                        (recur nxt (if k (conj out k) out)))
            (= c "\r") (recur (if (= (get cs (inc i)) "\n") (+ i 2) (inc i)) (conj out :enter))
            (= c "\n") (recur (inc i) (conj out :enter))
            (contains? control-keys c) (recur (inc i) (conj out (get control-keys c)))
            (< (compare c " ") 0) (recur (inc i) out) ; other control bytes: ignored
            :else (recur (inc i) (conj out {:char c}))))))))

;; ── editing ─────────────────────────────────────────────────────────────────

(defn new-state
  "Fresh editor state. `history` is a vector of earlier lines, oldest first."
  [history]
  {:buf "" :cursor 0 :history (vec history) :hist-idx nil})

(defn- set-line [st line]
  (assoc st :buf line :cursor (count line)))

(defn- insert [st s]
  (let [{:keys [buf cursor]} st]
    (assoc st
           :buf (str (subs buf 0 cursor) s (subs buf cursor))
           :cursor (+ cursor (count s)))))

(defn- delete-before [st]
  (let [{:keys [buf cursor]} st]
    (if (zero? cursor)
      st
      (assoc st :buf (str (subs buf 0 (dec cursor)) (subs buf cursor)) :cursor (dec cursor)))))

(defn- delete-at [st]
  (let [{:keys [buf cursor]} st]
    (if (>= cursor (count buf))
      st
      (assoc st :buf (str (subs buf 0 cursor) (subs buf (inc cursor)))))))

(defn- history-up [st]
  (let [{:keys [history hist-idx]} st
        n (count history)]
    (cond
      (zero? n) st
      (nil? hist-idx) (-> st (assoc :draft (:buf st) :hist-idx (dec n)) (set-line (get history (dec n))))
      (pos? hist-idx) (-> st (assoc :hist-idx (dec hist-idx)) (set-line (get history (dec hist-idx))))
      :else st)))

(defn- history-down [st]
  (let [{:keys [history hist-idx]} st]
    (cond
      (nil? hist-idx) st
      (< hist-idx (dec (count history)))
      (-> st (assoc :hist-idx (inc hist-idx)) (set-line (get history (inc hist-idx))))
      :else (-> st (assoc :hist-idx nil) (set-line (or (:draft st) "")) (dissoc :draft)))))

(defn apply-key
  "Next editor state after `key`. Sets :done to :enter, :interrupt or :eof
  when the key ends the line. Ctrl-D (:eof) ends input only on an empty line;
  otherwise it deletes forward, as in bash."
  [st key]
  (let [{:keys [buf cursor]} st]
    (if (map? key)
      (insert st (:char key))
      (case key
        :left      (assoc st :cursor (max 0 (dec cursor)))
        :right     (assoc st :cursor (min (count buf) (inc cursor)))
        :home      (assoc st :cursor 0)
        :end       (assoc st :cursor (count buf))
        :backspace (delete-before st)
        :delete    (delete-at st)
        :up        (history-up st)
        :down      (history-down st)
        :enter     (assoc st :done :enter)
        :interrupt (assoc st :done :interrupt)
        :eof       (if (= buf "") (assoc st :done :eof) (delete-at st))
        st))))

(defn add-history
  "History `h` plus `line` (trimmed), unless it is blank or repeats the newest entry."
  [h line]
  (let [l (ec.str/trim (str line))]
    (if (or (= l "") (= l (peek h)))
      h
      (conj h l))))

;; ── drawing ─────────────────────────────────────────────────────────────────

(defn render
  "Terminal bytes that redraw `prompt` + the current line in place: return to
  column 0, draw, erase the rest of the row, then move the cursor back to its
  column. Single-row lines only (long lines wrap without cursor tracking)."
  [prompt st]
  (let [{:keys [buf cursor]} st
        back (- (count buf) cursor)]
    (str "\r" prompt buf esc "[K" (if (pos? back) (str esc "[" back "D") ""))))
