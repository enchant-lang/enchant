; ui/behavior/state.bl — facts and their witnesses: the join between look and behavior.
;
; ── The idea ──────────────────────────────────────────────────────────
;
; A FACT is a named truth about a part: it is selected, it is disabled, the
; cursor is on it, its value is 40. A WITNESS is how the page shows that
; truth: a pseudo-class, an ARIA attribute, a data attribute, a custom
; property. One table says which.
;
; Three readers use the same table, so they cannot disagree:
;
;   the view        `attrs` turns a part's facts into its attributes
;   the stylesheet  `selector` turns a fact into the selector that sees it
;   an agent/test   `read` turns attributes back into facts
;
; A behavior (ui.behavior.interaction) only ever produces facts; a look (ui.style) only
; ever conditions on facts. Neither names an attribute or a selector.
;
; Host-neutral: nothing here touches a process, a DOM or a clock.

(ns ui.behavior.state)

(def witness
  "fact → [kind name]. :pseudo is a CSS pseudo-class the browser maintains;
   :aria and :data are attributes the view writes; :var is a number carried as
   a custom property (and as aria-valuenow, so assistive tech reads it too)."
  {:hover       [:pseudo "hover"]
   :pressed     [:pseudo "active"]
   :focus       [:pseudo "focus-visible"]
   :within      [:pseudo "focus-within"]
   :disabled    [:aria "disabled"]
   :selected    [:aria "selected"]
   :checked     [:aria "checked"]
   :expanded    [:aria "expanded"]
   :invalid     [:aria "invalid"]
   :busy        [:aria "busy"]
   :current     [:data "current"]
   :open        [:data "open"]
   :cursor      [:data "cursor"]
   :dragging    [:data "dragging"]
   :lifted      [:data "lifted"]
   :carrying    [:data "carrying"]
   :can-drop    [:data "can-drop"]
   :cannot-drop [:data "cannot-drop"]
   :drop-over   [:data "over"]
   :active      [:data "active"]
   :done        [:data "done"]
   :empty       [:data "empty"]
   :value       [:var "value"]})

(defn known? "Whether `fact` has a witness." [fact] (contains? witness fact))

(def precedence
  "When two facts both hold and a look says something different for each
   (and nothing for the pair), the LATER one here decides. Pointer feedback is
   weakest; what the person chose outranks where they are; what the part is
   doing outranks both; unavailable ends the argument. Stated once, so no
   stylesheet depends on the order a map happened to print in."
  [:within :hover :focus :cursor :current :expanded :open :checked :selected
   :active :done :empty :value :invalid :pressed :cannot-drop :can-drop
   :drop-over :carrying :lifted :dragging :busy :disabled])

(def ^:private rank-of
  (reduce (fn [m f] (assoc m f (inc (count m)))) {} precedence))

(defn rank
  "A fact's place in `precedence` (1-based); the rank of several is the highest."
  [facts]
  (reduce (fn [acc f] (max acc (get rank-of f 0))) 0 facts))

(defn check!
  "Return `fact`, or throw naming it: a look or a part that names a fact with
   no witness could never be seen, so it is refused where it is written."
  [fact]
  (if (known? fact)
    fact
    (throw (str "ui.behavior.state: no witness for " (pr-str fact)
                " — known facts are " (pr-str (vec (sort (map name (keys witness)))))))))

(defn selector
  "The CSS selector that sees `fact`. A pseudo-class can also be forced with
   data-fx, so a gallery shows hover and focus without a pointer."
  [fact]
  (let [w (get witness (check! fact)) kind (nth w 0) n (nth w 1)]
    (cond (= kind :pseudo) (str ":is(:" n ",[data-fx~=" n "])")
          (= kind :aria) (str "[aria-" n "=true]")
          (= kind :var) (str "[style*=\"--" n ":\"]")
          :else (str "[data-" n "]"))))

(def ^:private attr-of
  "fact → [kind attribute], computed once: the view asks on every part."
  (reduce (fn [m kv]
            (let [w (second kv) kind (nth w 0) n (nth w 1)]
              (assoc m (first kv)
                     [kind (cond (= kind :aria) (keyword (str "aria-" n))
                                 (= kind :data) (keyword (str "data-" n))
                                 :else n)])))
          {} (seq witness)))

(defn- with-style [m decl]
  (let [s (get m :style)]
    (assoc m :style (if (or (nil? s) (= "" s)) decl (str s ";" decl)))))

(defn into-attrs
  "Add a part's facts to its attributes, each through its witness. An ARIA
   fact is written true or false; a data fact is present or absent; a forced
   pseudo-class joins data-fx; a :var fact is a custom property."
  [attrs facts]
  (loop [es (seq facts) m attrs]
    (if (empty? es)
      m
      (let [e (first es) v (second e) w (get attr-of (check! (first e)))
            kind (nth w 0) a (nth w 1)]
        (recur (rest es)
               (cond (= kind :aria) (assoc m a (if v "true" "false"))
                     (= kind :data) (if v (assoc m a "") m)
                     (= kind :var) (if (nil? v) m (assoc (with-style m (str "--" a ":" v)) :aria-valuenow (str v)))
                     :else (if v (assoc m :data-fx (if (contains? m :data-fx) (str (get m :data-fx) " " a) a)) m)))))))

(defn attrs "What a part's facts become in the page." [facts] (into-attrs {} facts))

(defn read
  "The facts an attribute map witnesses: the inverse of `attrs`, for a test or
   an agent reading a rendered part. Pseudo-classes are only readable when forced."
  [attrs]
  (reduce (fn [m kv]
            (let [fact (first kv) w (second kv) kind (nth w 0) a (nth w 1)]
              (cond (= kind :aria) (if (contains? attrs a) (assoc m fact (= "true" (get attrs a))) m)
                    (= kind :data) (if (contains? attrs a) (assoc m fact true) m)
                    (= kind :var) (if (contains? attrs :aria-valuenow) (assoc m fact (get attrs :aria-valuenow)) m)
                    :else (if (includes? (str " " (get attrs :data-fx "") " ") (str " " a " ")) (assoc m fact true) m))))
          {} (seq attr-of)))
