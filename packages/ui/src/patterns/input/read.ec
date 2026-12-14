; ui/patterns/input/read.bl — what a quick-add line says, and how it is drawn:
; pure, so the same functions run on the server and, compiled, in the page.
;
; Nothing here touches the store, the look registry or a process. The page
; host (ui/fold.js) runs this namespace compiled to JavaScript inside quick
; add's Live region, so the tokens follow the caret with no round trip; the
; server runs it again when the line is sent, against the store as it is
; then, and what is created is what that reading says.
;
; Drawing takes a `part` function — (part kind opts? & children) → hiccup —
; instead of calling ui.catalog: on the server it is ui.catalog/part, in the
; page it is a resolver over the kinds table the region's model carries. One
; definition of the markup, two places it is made.

(ns ui.patterns.input.read)

;; ── days ────────────────────────────────────────────────────────────

(defn days-from-civil
  "Days since 1970-01-01 of a calendar date (proleptic Gregorian)."
  [y m d]
  (let [y (if (<= m 2) (- y 1) y)
        era (quot (if (>= y 0) y (- y 399)) 400)
        yoe (- y (* era 400))
        mp (if (> m 2) (- m 3) (+ m 9))
        doy (+ (quot (+ (* 153 mp) 2) 5) (- d 1))
        doe (+ (* yoe 365) (quot yoe 4) (- 0 (quot yoe 100)) doy)]
    (+ (* era 146097) doe -719468)))

(defn civil-from-days
  "[y m d] of a count of days since 1970-01-01."
  [z]
  (let [z (+ z 719468)
        era (quot (if (>= z 0) z (- z 146096)) 146097)
        doe (- z (* era 146097))
        yoe (quot (+ (- doe (quot doe 1460)) (quot doe 36524) (- 0 (quot doe 146096))) 365)
        y (+ yoe (* era 400))
        doy (- doe (+ (* 365 yoe) (quot yoe 4) (- 0 (quot yoe 100))))
        mp (quot (+ (* 5 doy) 2) 153)
        d (+ (- doy (quot (+ (* 153 mp) 2) 5)) 1)
        m (if (< mp 10) (+ mp 3) (- mp 9))]
    [(if (<= m 2) (+ y 1) y) m d]))

(defn pad2 [n] (if (< n 10) (str "0" n) (str n)))
(defn iso [ymd] (str (nth ymd 0) "-" (pad2 (nth ymd 1)) "-" (pad2 (nth ymd 2))))

(defn- int-of [s]
  (if (and (string? s) (some? (Regex/run (Regex/compile! "^-?[0-9]+$") s))) (ec.data.codec/parse-integer s) nil))

(defn parse-iso [s]
  (let [ps (String/split (str s) "-")]
    (if (or (< (count ps) 3) (some nil? (map int-of (take 3 ps)))) nil
        (into [] (map int-of (take 3 ps))))))

(def month-names ["January" "February" "March" "April" "May" "June" "July" "August" "September" "October" "November" "December"])
(defn shown-date [ymd] (str (nth ymd 2) " " (subs (nth month-names (- (nth ymd 1) 1)) 0 3) " " (nth ymd 0)))

;; ── words ───────────────────────────────────────────────────────────

(defn- lower [s] (String/downcase (str s)))
(defn text-of [v] (if (keyword? v) (name v) (str v)))
(def ^:private day-ms 86400000)
(def ^:private weekdays ["mon" "tue" "wed" "thu" "fri" "sat" "sun"])
(def ^:private months ["jan" "feb" "mar" "apr" "may" "jun" "jul" "aug" "sep" "oct" "nov" "dec"])

(defn handle
  "The word that names an option after its sigil: its key when the key is a
   word, else the first word of its label."
  [o]
  (let [k (text-of (nth o 0))]
    (if (some? (Regex/run (Regex/compile! "^[a-z][a-z-]*$") k)) k
        (lower (first (String/split (String/replace (str (nth o 1)) (Regex/compile! "[^A-Za-z0-9 ]") "") " "))))))

(defn matches
  "Options a word names: its handle or key starts with it, or a word of its label does."
  [options w]
  (let [w (lower w)]
    (filter (fn [o]
              (or (String/starts_with? (handle o) w)
                  (String/starts_with? (lower (text-of (nth o 0))) w)
                  (some (fn [x] (String/starts_with? (lower x) w)) (String/split (str (nth o 1)) " "))))
            options)))

(defn day-of
  "A day word as the day it names, counted from `now` (ms): today, tomorrow,
   mon…sun (the next one), 3d, 2w, 2026-12-03, dec3. Nil if it names none."
  [w now]
  (let [w (lower w)
        today (quot now day-ms)
        dow (mod (+ today 3) 7) ; Monday 0
        wd (first (filter (fn [i] (String/starts_with? w (nth weekdays i))) (range 7)))
        n-of (fn [suffix] (if (String/ends_with? w suffix) (int-of (subs w 0 (- (count w) 1))) nil))
        iso (parse-iso w)
        mon (first (filter (fn [i] (and (> (count w) 3) (String/starts_with? w (nth months i)) (some? (int-of (subs w 3))))) (range 12)))]
    (cond (or (= w "today") (= w "tod")) today
          (or (= w "tomorrow") (= w "tmr") (= w "tom")) (inc today)
          (and (some? wd) (>= (count w) 3)) (let [ahead (mod (- wd dow) 7)] (+ today (if (= 0 ahead) 7 ahead)))
          (some? (n-of "d")) (+ today (n-of "d"))
          (some? (n-of "w")) (+ today (* 7 (n-of "w")))
          (some? iso) (apply days-from-civil iso)
          (some? mon) (let [y (nth (civil-from-days today) 0)
                            d (days-from-civil y (inc mon) (int-of (subs w 3)))]
                        (if (< d today) (days-from-civil (inc y) (inc mon) (int-of (subs w 3))) d))
          :else nil)))

(def ^:private day-words ["today" "tomorrow" "mon" "tue" "wed" "thu" "fri" "sat" "sun" "3d" "1w"])

(defn- shown-day [days now]
  (let [today (quot now day-ms) ymd (civil-from-days days)]
    (cond (= days today) "Today"
          (= days (inc today)) "Tomorrow"
          (< (- days today) 7) (nth ["Monday" "Tuesday" "Wednesday" "Thursday" "Friday" "Saturday" "Sunday"] (mod (+ days 3) 7))
          :else (shown-date ymd))))

;; ── reading a line ──────────────────────────────────────────────────

(defn- read-token
  "One sigil word, read by its sigil: {:ok value :shows text} or {:why text},
   with :typing true while it can still become something."
  [sg v now typing]
  (case (:kind sg)
    :choice (let [ms (matches (:options sg) v)
                  exact (filter (fn [o] (= (lower v) (handle o))) ms)
                  one (cond (= 1 (count exact)) (first exact) (= 1 (count ms)) (first ms) :else nil)]
              (cond (= "" v) {:typing true :why (str (:label sg) "…")}
                    (some? one) {:ok (nth one 0) :shows (str (nth one 1))}
                    (and typing (empty? ms)) {:typing true :why (str (:label sg) "…")}
                    (empty? ms) {:why (str "No " (lower (:label sg)) " called “" v "”")}
                    typing {:typing true :why (str (:label sg) "…")}
                    :else {:why (str "“" v "” could be " (join " or " (map (fn [o] (str (nth o 1))) (take 3 ms))))}))
    :number (let [n (int-of v) r (:range sg)]
              (cond (= "" v) {:typing true :why (str (:label sg) "…")}
                    (and typing (nil? n)) {:typing true :why (str (:label sg) "…")}
                    (nil? n) {:why (str (:label sg) " is a number, not “" v "”")}
                    (and (some? r) (or (< n (nth r 0)) (> n (nth r 1))))
                    {:why (str (:label sg) " is between " (nth r 0) " and " (nth r 1))}
                    :else {:ok n :shows (str n)}))
    :date (let [d (day-of v now)]
            (cond (= "" v) {:typing true :why (str (:label sg) "…")}
                  (some? d) {:ok (+ (* d day-ms) (* 17 3600000)) :shows (shown-day d now)}
                  typing {:typing true :why (str (:label sg) "…")}
                  :else {:why (str "No day called “" v "”")}))
    {:why "?"}))

(defn- suggestions [sg v line-without]
  (let [mk (fn [word label] {:label label :text (str line-without (:sigil sg) word " ")})]
    (case (:kind sg)
      :choice (into [] (map (fn [o] (mk (handle o) (str (nth o 1)))) (take 6 (matches (:options sg) v))))
      :date (into [] (map (fn [w] (mk w w)) (filter (fn [w] (String/starts_with? w (lower v))) day-words)))
      [])))

(defn completions
  "Every completion the line can offer, for the page to narrow as it is typed:
   [{:match \"@ grace grace hopper\" :complete \"@grace\" :label \"Grace Hopper\"}].
   :match is the sign, then the words that select it. At most 40 per sign."
  [sigils]
  (into []
    (mapcat (fn [sg]
              (case (:kind sg)
                :choice (map (fn [o] {:match (lower (str (:sigil sg) " " (handle o) " " (text-of (nth o 0)) " " (nth o 1)))
                                      :complete (str (:sigil sg) (handle o)) :label (str (nth o 1))})
                             (take 40 (:options sg)))
                :date (map (fn [w] {:match (str (:sigil sg) " " w) :complete (str (:sigil sg) w) :label w}) day-words)
                []))
            sigils)))

(defn parse
  "Text read by `sigils` at time `now`: {:name :params :chips :suggest :refused}.
   A word that starts with a sigil sets that sigil's parameter (the last one
   wins); every other word is the name. The word being typed (no space after
   it yet) is :typing and suggests its completions; it refuses nothing until
   it is finished."
  [sigils text now]
  (let [text (str text)
        ends-open (and (> (count text) 0) (not (String/ends_with? text " ")))
        words (into [] (filter (fn [w] (not (= "" w))) (String/split text " ")))
        n (count words)
        by-sigil (fn [w] (first (filter (fn [sg] (and (> (count w) 0) (String/starts_with? w (:sigil sg)))) sigils)))
        read (into []
               (map-indexed
                 (fn [i w]
                   (let [sg (by-sigil w)]
                     (if (nil? sg) {:word w}
                       (let [typing (and ends-open (= i (dec n)))
                             v (subs w (count (:sigil sg)))]
                         (merge {:word w :sigil sg :typing typing} (read-token sg v now typing))))))
                 words))
        tokens (filter (fn [r] (some? (:sigil r))) read)
        name (join " " (map :word (filter (fn [r] (nil? (:sigil r))) read)))
        chips (into [] (map (fn [r] {:sigil (:sigil (:sigil r)) :param (:param (:sigil r)) :label (:label (:sigil r))
                                     :kind (:kind (:sigil r)) :lead (:lead (:sigil r)) :range (:range (:sigil r))
                                     :word (:word r) :ok (contains? r :ok) :value (:ok r) :shows (or (:shows r) (:why r))
                                     :typing (= true (:typing r))})
                            tokens))
        params (reduce (fn [m r] (if (contains? r :ok) (assoc m (:param (:sigil r)) (:ok r)) m)) {} tokens)
        last-r (last read)
        ;; the word being typed is offered its completions, even when it
        ;; already names one: Tab finishes it and moves on
        suggest (if (and ends-open (some? (:sigil last-r)))
                  (into [] (filter (fn [s] (not (= (:text s) (str text " "))))
                                   (suggestions (:sigil last-r) (subs (:word last-r) (count (:sigil (:sigil last-r))))
                                                (str (join " " (butlast words)) (if (> n 1) " " "")))))
                  [])
        refused (first (filter (fn [c] (and (not (:ok c)) (not (:typing c)))) chips))]
    {:name (String/trim name) :params params :chips chips :suggest suggest
     :refused (if (some? refused) (:shows refused) nil)}))

(defn without
  "The text with one word taken out (a chip's ×)."
  [text word]
  (let [ws (into [] (filter (fn [w] (not (= "" w))) (String/split (str text) " ")))
        i (first (filter (fn [i] (= word (nth ws i))) (range (count ws))))]
    (str (join " " (if (nil? i) ws (concat (take i ws) (drop (inc i) ws)))) " ")))

;; ── mentions ────────────────────────────────────────────────────────

(defn mentions
  "Prose as pieces: [:text s] and [:mention key label] for each @handle that
   names one of `people` ([[key label] …], matched by handle exactly), so a
   mention reads as the person it names. Punctuation after a handle stays text."
  [text people]
  (let [ws (String/split (str text) " ")
        piece (fn [w]
                (let [m (Regex/run (Regex/compile! "^@([A-Za-z][A-Za-z0-9-]*)(.*)$") w)
                      who (if (nil? m) nil (first (filter (fn [o] (= (lower (nth m 1)) (handle o))) people)))]
                  (if (nil? who) [[:text w]]
                    (if (= "" (nth m 2)) [[:mention (nth who 0) (str (nth who 1))]]
                        [[:mention (nth who 0) (str (nth who 1))] [:text (nth m 2)]]))))]
    (loop [xs (seq ws) acc [] first? true]
      (if (empty? xs) acc
        (recur (rest xs)
               (into (if first? acc (conj acc [:text " "])) (piece (first xs)))
               false)))))

;; ── drawing ─────────────────────────────────────────────────────────

(def day-mark
  [:svg {:viewBox "0 0 12 12" :width "12" :height "12" :aria-hidden "true"}
   [:rect {:x "1.5" :y "2.5" :width "9" :height "8" :rx "1.6" :fill "none" :stroke "currentColor" :stroke-width "1.2"}]
   [:path {:d "M1.5 5h9M4 1.2v2.4M8 1.2v2.4" :stroke "currentColor" :stroke-width "1.2" :stroke-linecap "round"}]])

(defn two-letters [s]
  (let [ws (filter (fn [w] (not (= "" w))) (String/split (str s) " "))]
    (String/upcase (apply str (map (fn [w] (subs w 0 1)) (take 2 ws))))))

(defn lead
  "A token's lead, drawn from what it holds:
   [:person \"Grace Hopper\"] two letters on a face, [:day] a calendar,
   [:level 0..100] a short bar, [:sign \"@\"] the sign that was typed."
  [part l]
  (case (nth l 0)
    :person (part :token-lead {:data-lead "person" :aria-hidden "true"} (two-letters (nth l 1)))
    :day (part :token-lead {:data-lead "day" :aria-hidden "true"} day-mark)
    :level (part :token-lead {:data-lead "level" :aria-hidden "true"}
             [:span {:data-level "" :style (str "--pct:" (max 0 (min 100 (nth l 1))))}])
    :sign (part :token-lead {:data-lead "sign" :aria-hidden "true"} (nth l 1))
    nil))

(defn token
  "One chosen thing: {:key :lead :what :says :state (:refused|:typing)
   :on-remove term :x-attrs {…}}. The × is drawn when there is a way to take
   it out: an :on-remove term, or :x-attrs alone (the page handles it)."
  [part opts]
  (let [named (or (:what opts) (:says opts))]
    (part :token (merge {:key (str (get opts :key (:says opts)))}
                        (case (:state opts) :refused {:data-refused ""} :typing {:data-typing ""} {}))
      (if (some? (:lead opts)) (lead part (:lead opts)) nil)
      (if (some? (:what opts)) [:span {:data-what ""} (:what opts)] nil)
      [:span {:data-says ""} (:says opts)]
      (if (or (some? (:on-remove opts)) (some? (:x-attrs opts)))
        (part :token-x (merge {:type "button" :aria-label (str "Remove " named)}
                              (if (some? (:on-remove opts)) {:on-click (:on-remove opts)} {})
                              (get opts :x-attrs {}))
          "×")
        nil))))

(defn lead-of
  "What a chip draws first: a person's face, a day, a level on its range; the
   sign that was typed while it is still being typed, or when it is refused."
  [c]
  (cond (or (:typing c) (not (:ok c))) [:sign (:sigil c)]
        (= :person (:lead c)) [:person (:shows c)]
        (= :date (:kind c)) [:day]
        (and (= :number (:kind c)) (some? (:range c)))
        (let [lo (nth (:range c) 0) hi (nth (:range c) 1)]
          [:level (if (= hi lo) 0 (quot (* 100 (- (:value c) lo)) (- hi lo)))])
        :else [:sign (:sigil c)]))

(defn hints
  "A row of key hints: [[\"@\" \"owner\"] [\"↵\" \"add\"]]."
  [part rows]
  (part :motif-hints {:aria-hidden "true"}
    (into [] (map (fn [r] (part :motif-hint (into [] (map (fn [k] (part :kbd k)) (butlast r))) [:span (last r)])) rows))))

(defn understood
  "What the line says so far: its name, then a token per sign word, or the
   hints while it is empty. `on-text` turns a text into the term that sets
   the line (a chip's × sets it without that chip's word); nil draws the ×
   with the text it leaves as data-without, for the page to set itself."
  [part sigils p text on-text]
  (let [chip (fn [c]
               (let [left (without text (:word c))]
                 (token part {:key (:word c) :lead (lead-of c)
                              :what (if (or (:typing c) (:ok c)) (:label c) nil)
                              :says (:shows c)
                              :state (cond (:typing c) :typing (not (:ok c)) :refused :else nil)
                              :on-remove (if (or (:typing c) (nil? on-text)) nil (on-text left))
                              :x-attrs (if (:typing c) nil
                                         (merge {:data-remove-chip ""} (if (nil? on-text) {:data-without left} {})))})))]
    (into []
      (concat
        [(if (= "" (:name p)) nil [:span {:key "name" :data-name ""} (:name p)])]
        (map chip (:chips p))
        [(if (and (= "" (:name p)) (empty? (:chips p)))
           (hints part (concat (map (fn [sg] [(:sigil sg) (lower (:label sg))]) sigils) [["⇥" "complete"] ["↵" "add"]]))
           nil)]))))

(defn understand
  "The page's entry point: read `text` and draw it. Answers
   {:tree [children …] :refused why-or-nil :ready bool}."
  [part sigils text now]
  (let [p (parse sigils text now)]
    {:tree (understood part sigils p text nil)
     :refused (:refused p)
     :ready (and (not (= "" (:name p))) (nil? (:refused p)))}))

;; ── in the page ─────────────────────────────────────────────────────
;;
;; The region's model arrives as JSON: string keys, strings for keywords. The
;; page calls `understand-page`; it reads the model, draws with `page-part`
;; (the kinds table stands in for ui.style's registry) and answers hiccup in
;; the wire's own shape, which live's client renders as it renders a patch.

(defn- kw [x] (if (string? x) (keyword x) x))

(defn- sigil-of [m]
  (if (contains? m :sigil) m
    {:sigil (get m "sigil") :param (kw (get m "param")) :label (get m "label")
     :kind (kw (get m "kind")) :lead (kw (get m "lead")) :range (get m "range")
     :options (get m "options" [])}))

(defn page-part
  "(part kind opts? & children) over a kinds table {\"token\" {\"tag\" \"span\" \"role\" …}}:
   the markup ui.catalog/part makes, from the facts the server sent."
  [kinds]
  (fn [kind & args]
    (let [k (name kind)
          m (get kinds k {})
          a0 (first args)
          has (map? a0)
          opts (if has a0 {})
          o (assoc opts :data-part k)
          o (if (and (some? (get m "role")) (not (contains? opts :role))) (assoc o :role (get m "role")) o)]
      (into [(keyword (get m "tag" "div")) o] (if has (rest args) args)))))

(defn wire
  "Hiccup as the wire carries it: tags and keys as strings, seqs as vectors."
  [x]
  (cond (vector? x) (if (keyword? (first x))
                      (into [(name (first x))] (map wire (rest x)))
                      (into [] (map wire x)))
        (map? x) (into {} (map (fn [kv] [(if (keyword? (nth kv 0)) (name (nth kv 0)) (nth kv 0)) (wire (nth kv 1))]) x))
        (keyword? x) (name x)
        (seq? x) (into [] (map wire x))
        :else x))

(defn understand-page
  "The page's call: {\"tree\" [child …] \"refused\" why \"ready\" bool}."
  [model text now]
  (let [r (understand (page-part (get model "kinds" {})) (into [] (map sigil-of (get model "sigils" []))) text now)]
    {"tree" (wire (:tree r)) "refused" (:refused r) "ready" (:ready r)}))
