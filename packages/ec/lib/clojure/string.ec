;; Pure-Enchant `clojure.string` implementation.
;; Zero BEAM references; built strictly on native `ec.str/*` and `ec.re/*`.

(ns clojure.string
  (:refer-clojure :exclude [replace reverse]))

(defn- require-str! [s]
  (if (nil? s)
    (throw (ex-info "NullPointerException: string argument cannot be nil" {}))
    (str s)))

(defn- char-or-str [x]
  (cond
    (int? x) (ec.str/from-unicode x)
    (string? x) x
    :else (str x)))

(defn reverse
  "Returns s with its characters reversed."
  [s]
  (let [s (require-str! s)]
    (apply str (ec.core/reverse (ec.str/graphemes s)))))

(defn re-quote-replacement
  "Given a replacement string that you wish to be a literal replacement for a
   pattern match in replace or replace-first, do the necessary escaping of
   special characters in the replacement."
  [replacement]
  (let [s (require-str! replacement)]
    (-> s
        (ec.str/replace "\\" "\\\\")
        (ec.str/replace "$" "\\$"))))

(defn- unescape-replacement
  "Interpret Java/Clojure regex replacement escapes (`\\$` -> `$`, `\\\\` -> `\\`, `$0`/`$1`.. -> group)."
  [rep groups]
  (let [cps (ec.str/graphemes rep)
        n (count cps)]
    (loop [i 0 out []]
      (if (>= i n)
        (apply str out)
        (let [c (nth cps i)]
          (cond
            (and (= c "\\") (< (inc i) n))
            (recur (+ i 2) (conj out (nth cps (inc i))))

            (and (= c "$") (< (inc i) n))
            (let [d (nth cps (inc i))
                  idx (case d
                        "0" 0 "1" 1 "2" 2 "3" 3 "4" 4
                        "5" 5 "6" 6 "7" 7 "8" 8 "9" 9
                        nil)]
              (if (and idx (< idx (count groups)))
                (recur (+ i 2) (conj out (or (nth groups idx) "")))
                (recur (inc i) (conj out c))))

            :else
            (recur (inc i) (conj out c))))))))

(defn- replace-re-once [s re replacement]
  (let [spans (ec.re/find-index re s)]
    (if (nil? spans)
      s
      (let [s0 (first spans)
            start (nth s0 0)
            len (nth s0 1)
            prefix (ec.str/binary-part s 0 start)
            suffix (ec.str/binary-part s (+ start len) (- (ec.str/byte-size s) (+ start len)))
            groups (mapv (fn [sp]
                           (let [st (nth sp 0) ln (nth sp 1)]
                             (if (< st 0) nil (ec.str/binary-part s st ln))))
                         spans)
            rep-str (if (fn? replacement)
                      (str (replacement (if (= 1 (count groups)) (first groups) groups)))
                      (unescape-replacement (str replacement) groups))]
        (str prefix rep-str suffix)))))

(defn- replace-re-all [s re replacement]
  (loop [rem s acc []]
    (let [spans (ec.re/find-index re rem)]
      (if (nil? spans)
        (apply str (conj acc rem))
        (let [s0 (first spans)
              start (nth s0 0)
              len (nth s0 1)
              prefix (ec.str/binary-part rem 0 start)
              groups (mapv (fn [sp]
                             (let [st (nth sp 0) ln (nth sp 1)]
                               (if (< st 0) nil (ec.str/binary-part rem st ln))))
                           spans)
              rep-str (if (fn? replacement)
                        (str (replacement (if (= 1 (count groups)) (first groups) groups)))
                        (unescape-replacement (str replacement) groups))
              next-pos (+ start len)
              total (ec.str/byte-size rem)]
          (if (= len 0)
            (if (>= next-pos total)
              (apply str (conj acc prefix rep-str))
              (recur (ec.str/binary-part rem (inc next-pos) (- total (inc next-pos)))
                     (conj acc prefix rep-str (ec.str/binary-part rem next-pos 1))))
            (recur (ec.str/binary-part rem next-pos (- total next-pos))
                   (conj acc prefix rep-str))))))))

(defn replace
  "Replaces all instance of match with replacement in s."
  [s match replacement]
  (let [s (require-str! s)]
    (cond
      (ec.re/regex? match)
      (replace-re-all s match replacement)

      (or (int? match) (string? match))
      (ec.str/replace s (char-or-str match) (char-or-str replacement))

      :else
      (throw (ex-info (str "Invalid match arg: " match) {:match match})))))

(defn replace-first
  "Replaces the first instance of match with replacement in s."
  [s match replacement]
  (let [s (require-str! s)]
    (cond
      (ec.re/regex? match)
      (replace-re-once s match replacement)

      (or (int? match) (string? match))
      (let [m (char-or-str match)
            r (char-or-str replacement)
            idx (ec.str/index-of s m)]
        (if (nil? idx)
          s
          (str (subs s 0 idx) r (subs s (+ idx (ec.str/length m))))))

      :else
      (throw (ex-info (str "Invalid match arg: " match) {:match match})))))

(defn join
  "Returns a string of all elements in coll, as returned by (seq coll),
   separated by an optional separator."
  ([coll]
   (apply str coll))
  ([separator coll]
   (let [sep (char-or-str separator)]
     (loop [s (seq coll) out []]
       (if s
         (recur (next s)
                (if (empty? out)
                  (conj out (str (first s)))
                  (conj (conj out sep) (str (first s)))))
         (apply str out))))))

(defn capitalize
  "Converts first character of the string to upper-case, all other characters to lower-case."
  [s]
  (let [s (require-str! s)]
    (if (< (ec.str/length s) 2)
      (ec.str/upcase s)
      (str (ec.str/upcase (subs s 0 1))
           (ec.str/downcase (subs s 1))))))

(defn upper-case
  "Converts string to all upper-case."
  [s]
  (ec.str/upcase (require-str! s)))

(defn lower-case
  "Converts string to all lower-case."
  [s]
  (ec.str/downcase (require-str! s)))

(defn split
  "Splits string on a regular expression. Optional argument limit is the maximum
   number of parts. Not lazy."
  ([s re]
   (let [s (require-str! s)
         parts (ec.re/split re s)]
     (loop [v (vec parts)]
       (if (and (pos? (count v)) (= "" (peek v)))
         (recur (pop v))
         v))))
  ([s re limit]
   (let [s (require-str! s)]
     (cond
       (pos? limit) (vec (ec.re/split re s (int limit)))
       (zero? limit) (split s re)
       :else (vec (ec.re/split re s))))))

(defn split-lines
  "Splits s on \\n or \\r\\n. Trailing empty lines are not returned."
  [s]
  (split s #"\r?\n"))

(defn trim
  "Removes whitespace from both ends of string."
  [s]
  (ec.str/trim (require-str! s)))

(defn triml
  "Removes whitespace from the left side of string."
  [s]
  (ec.str/trim-left (require-str! s)))

(defn trimr
  "Removes whitespace from the right side of string."
  [s]
  (ec.str/trim-right (require-str! s)))

(defn trim-newline
  "Removes all trailing newline \\n or return \\r characters from string."
  [s]
  (let [s (require-str! s)
        cps (ec.str/graphemes s)]
    (loop [n (count cps)]
      (if (zero? n)
        ""
        (let [c (nth cps (dec n))]
          (if (or (= c "\n") (= c "\r"))
            (recur (dec n))
            (apply str (subvec cps 0 n))))))))

(defn blank?
  "True if s is nil, empty, or contains only whitespace."
  [s]
  (if (nil? s)
    true
    (= "" (ec.str/trim (str s)))))

(defn escape
  "Return a new string, using cmap to escape each character ch from s as follows:
   If (cmap ch) is nil, append ch to the new string.
   If (cmap ch) is non-nil, append (str (cmap ch)) instead."
  [s cmap]
  (let [s (require-str! s)
        cps (ec.str/codepoints s)]
    (apply str
      (mapv (fn [cp]
              (let [ch (ec.str/from-unicode cp)
                    rep (cond
                          (contains? cmap cp) (get cmap cp)
                          (contains? cmap ch) (get cmap ch)
                          :else nil)]
                (if (nil? rep)
                  ch
                  (char-or-str rep))))
            cps))))

(defn index-of
  "Return index of value (string or char) in s, optionally searching forward from from-index."
  ([s value]
   (ec.str/index-of (require-str! s) (char-or-str value)))
  ([s value from-index]
   (let [s (require-str! s)
         needle (char-or-str value)
         len (ec.str/length s)
         start (max 0 (int from-index))]
     (if (> start len)
       nil
       (let [idx (ec.str/index-of (subs s start) needle)]
         (when idx (+ start idx)))))))

(defn last-index-of
  "Return last index of value (string or char) in s, optionally searching backward from from-index."
  ([s value]
   (ec.str/last-index-of (require-str! s) (char-or-str value)))
  ([s value from-index]
   (let [s (require-str! s)
         needle (char-or-str value)
         len (ec.str/length s)
         nlen (ec.str/length needle)
         fi (int from-index)]
     (if (< fi 0)
       nil
       (let [end (min len (+ fi nlen))]
         (ec.str/last-index-of (subs s 0 end) needle))))))

(defn starts-with?
  "True if s starts with substr."
  [s substr]
  (ec.str/starts-with? (require-str! s) (require-str! substr)))

(defn ends-with?
  "True if s ends with substr."
  [s substr]
  (ec.str/ends-with? (require-str! s) (require-str! substr)))

(defn includes?
  "True if s includes substr."
  [s substr]
  (ec.str/contains? (require-str! s) (require-str! substr)))
