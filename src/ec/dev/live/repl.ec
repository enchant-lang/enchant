;; Enchant Standard Library — Pure-Enchant REPL Core, Bencode Codec & Loom Views (`ec.dev.live.repl`).
;;
;; Provides:
;;   - `check-form-balance`: S-expression delimiter balance checker (strings, escapes, comments)
;;   - `bencode-encode` / `bencode-decode`: pure-Enchant bencode with DoS depth/size caps
;;   - `banner-view` / `help-view` / `vars-view`: Loom TUI views via `ui.render.engine.surface.targets/print-tui!`
(ns ^:native ec.dev.live.repl
  (:require [clojure.string :as str]
            [ui.render.engine.surface.targets :as tui]))

;; ── 1. Multi-line S-Expression Balance Checker ──────────────────────────────

(defn- matching-close [open]
  (case open
    "(" ")"
    "[" "]"
    "{" "}"
    nil))

(defn check-form-balance
  "Analyze S-expression balance of `src`.
   Returns `:complete`, `:incomplete`, or `{:error string}`."
  [src]
  (let [s (str src)
        n (count s)]
    (loop [i 0
           stack []
           in-str? false
           esc? false
           in-comment? false
           saw-token? false]
      (if (>= i n)
        (cond
          in-str? :incomplete
          (seq stack) :incomplete
          :else :complete)
        (let [ch (subs s i (inc i))]
          (cond
            in-comment?
            (recur (inc i) stack false false (not= ch "\n") saw-token?)

            in-str?
            (cond
              esc? (recur (inc i) stack true false false true)
              (= ch "\\") (recur (inc i) stack true true false true)
              (= ch "\"") (recur (inc i) stack false false false true)
              :else (recur (inc i) stack true false false true))

            (= ch ";")
            (recur (inc i) stack false false true saw-token?)

            (= ch "\"")
            (recur (inc i) stack true false false true)

            (or (= ch "(") (= ch "[") (= ch "{"))
            (recur (inc i) (conj stack ch) false false false true)

            (or (= ch ")") (= ch "]") (= ch "}"))
            (if (empty? stack)
              {:error (str "unexpected closing '" ch "'")}
              (let [top (peek stack)]
                (if (= ch (matching-close top))
                  (recur (inc i) (pop stack) false false false true)
                  {:error (str "mismatched '" top "' closed by '" ch "'")})))

            :else
            (recur (inc i) stack false false false (or saw-token? (not (str/blank? ch))))))))))

;; ── 2. Pure-Enchant Bencode Codec (with DoS Depth & Length Caps) ────────────

(def max-bencode-depth 64)
(def max-bencode-str-len (* 32 1024 1024))

(defn bencode-encode
  "Encode an Enchant value (int, string, keyword, vector/seq, map) into a bencode string
   using a single lock-free linear `ec.buf/*` ByteBuf."
  [v]
  (let [b (ec.buf/new 128)]
    (letfn [(emit! [x]
              (cond
                (integer? x)
                (do (ec.buf/push! b "i") (ec.buf/push! b (str x)) (ec.buf/push! b "e"))

                (or (string? x) (keyword? x))
                (let [s (if (keyword? x) (name x) x)]
                  (ec.buf/push! b (str (ec.str/length s)))
                  (ec.buf/push! b ":")
                  (ec.buf/push! b s))

                (map? x)
                (do
                  (ec.buf/push! b "d")
                  (doseq [[k mv] (sort-by #(if (keyword? (first %)) (name (first %)) (str (first %))) x)]
                    (emit! (if (keyword? k) (name k) (str k)))
                    (emit! mv))
                  (ec.buf/push! b "e"))

                (sequential? x)
                (do
                  (ec.buf/push! b "l")
                  (doseq [item x] (emit! item))
                  (ec.buf/push! b "e"))

                :else
                (emit! (str x))))]
      (emit! v)
      (ec.buf/freeze b))))

(defn bencode-decode
  "Decode one bencode value from string `s` with depth & length limits.
   Returns `[value next-pos]` or throws on malformed/oversized input."
  ([s] (bencode-decode s 0 0))
  ([s pos depth]
   (when (> depth max-bencode-depth)
     (throw "bencode nesting depth exceeded"))
   (let [n (count s)]
     (when (>= pos n)
       (throw "unexpected end of bencode input"))
     (let [ch (subs s pos (inc pos))]
       (cond
         (= ch "i")
         (let [end (ec.str/index-of (subs s (inc pos)) "e")]
           (when (or (nil? end) (< end 0) (> end 32))
             (throw "invalid bencode integer"))
           (let [num-s (subs s (inc pos) (+ pos 1 end))]
             [(read-string num-s) (+ pos 2 end)]))

         (= ch "l")
         (loop [p (inc pos) acc []]
           (when (>= p n) (throw "truncated bencode list"))
           (if (= (subs s p (inc p)) "e")
             [acc (inc p)]
             (let [[item np] (bencode-decode s p (inc depth))]
               (recur np (conj acc item)))))

         (= ch "d")
         (loop [p (inc pos) acc {}]
           (when (>= p n) (throw "truncated bencode dict"))
           (if (= (subs s p (inc p)) "e")
             [acc (inc p)]
             (let [[k p1] (bencode-decode s p (inc depth))
                   [v p2] (bencode-decode s p1 (inc depth))]
               (recur p2 (assoc acc k v)))))

         :else
         (let [colon (ec.str/index-of (subs s pos) ":")]
           (when (or (nil? colon) (< colon 1) (> colon 12))
             (throw "invalid bencode string length"))
           (let [len (read-string (subs s pos (+ pos colon)))]
             (when (or (not (integer? len)) (< len 0) (> len max-bencode-str-len))
               (throw "bencode byte string length exceeds limit"))
             (let [start (+ pos colon 1)
                   end (+ start len)]
               (when (> end n) (throw "truncated bencode string"))
               [(subs s start end) end]))))))))

;; ── 3. Loom TUI Views for Interactive REPL ──────────────────────────────────

(defn banner-view [version ns-name]
  [:div {:look [:stack]}
   [:row {:look [:row :gap :tight]}
    [:span {:look {:type :title :tone :accent}} (str "✦ Enchant " version)]
    [:span {:look {:ink :muted}} (str "(ns " ns-name ") — type :help for meta-commands, :quit to exit")]]])

(defn help-view []
  [:div {:look [:stack]}
   [:div {:look {:type :heading :tone :warning}} "REPL META-COMMANDS:"]
   [:div {:look [:stack :pad [:none :tight]]}
    [:row {:look [:row :gap :tight]} [:span {:look {:type :mono :tone :info} :width 16} ":help"]     [:span "Show this help"]]
    [:row {:look [:row :gap :tight]} [:span {:look {:type :mono :tone :info} :width 16} ":ns [name]"] [:span "Show or switch current namespace"]]
    [:row {:look [:row :gap :tight]} [:span {:look {:type :mono :tone :info} :width 16} ":vars"]     [:span "List definitions in current namespace"]]
    [:row {:look [:row :gap :tight]} [:span {:look {:type :mono :tone :info} :width 16} ":load FILE"] [:span "Load and evaluate a source file"]]
    [:row {:look [:row :gap :tight]} [:span {:look {:type :mono :tone :info} :width 16} ":reset"]    [:span "Reset REPL runtime to a fresh core.bl state"]]
    [:row {:look [:row :gap :tight]} [:span {:look {:type :mono :tone :info} :width 16} ":quit"]     [:span "Exit REPL (also :q or Ctrl-D)"]]]])

(defn print-banner! [version ns-name & [opts]]
  (tui/print-tui! (banner-view version ns-name) (merge {:palette :workstation} opts)))

(defn print-help! [& [opts]]
  (tui/print-tui! (help-view) (merge {:palette :workstation} opts)))
