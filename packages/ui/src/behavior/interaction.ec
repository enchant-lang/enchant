; ui/behavior/interaction.bl — behaviors as folds. One source, every host.
;
; ── The idea ──────────────────────────────────────────────────────────
;
; A component library ships a behavior per component: a listbox, a menu, a
; combobox, a tab strip, a slider. Underneath there are only a few: a cursor
; over an ordered collection, a set of marks, a layer that opens and closes,
; a pointer path mapped into a value space. Each is a FOLD:
;
;   {:state  the starting state
;    :keys   gesture → term           ("ArrowDown" → [:move :next])
;    :step   (state, items, term) → state
;    :facts  (state, item) → the facts a part shows (see ui.behavior.state)}
;
; A component is a sum of folds (`fold+`): a listbox is cursor + marks +
; typeahead; a picker adds a layer; a slider is a drag over a track.
;
; A fold is also DATA. `(make [[:cursor] [:marks] [:typeahead]])` builds the
; fold from a closed vocabulary, so a part can carry its behavior as an
; attribute and the page host (ui/fold.js) can run the same steps with no
; code crossing the wire. tests/bl/ui/fold_test.bl and the host's own check
; hold the two to one checksum (`sweep`).
;
; Nothing here touches a DOM, a process or a clock, and all arithmetic is on
; integers, so the same functions run on BEAM (a render, a test, an agent's
; act) and compile to JavaScript unchanged.

(ns ui.behavior.interaction)

(defn- position [xs x]
  (loop [i 0]
    (cond (>= i (count xs)) nil
          (= (nth xs i) x) i
          :else (recur (inc i)))))

(defn- clamp [lo hi x] (max lo (min hi x)))
(defn- modulo [a n] (- a (* n (quot a n))))
(defn- distance [a b] (if (> a b) (- a b) (- b a)))

;; ── cursor: one current item in an ordered collection ───────────────

(defn cursor-move
  "The item `dir` (:next :prev :first :last) of `at` in `items`, wrapping."
  [items at dir]
  (let [n (count items) i (position items at)]
    (cond (= n 0) nil
          (= dir :first) (nth items 0)
          (= dir :last) (nth items (dec n))
          (nil? i) (nth items 0)
          (= dir :next) (nth items (modulo (inc i) n))
          :else (nth items (modulo (+ i (dec n)) n)))))

(def ^:private vertical-keys
  {"ArrowDown" [:move :next] "ArrowUp" [:move :prev] "Home" [:move :first] "End" [:move :last]})

(def ^:private horizontal-keys
  {"ArrowRight" [:move :next] "ArrowLeft" [:move :prev] "Home" [:move :first] "End" [:move :last]})

(defn cursor-along
  "The cursor fold along an axis: :vertical (a list) or :horizontal (a strip)."
  [axis]
  {:state {:at nil}
   :keys  (if (= axis :horizontal) horizontal-keys vertical-keys)
   :step  (fn [s items term]
            (if (= :move (first term))
              (assoc s :at (cursor-move items (:at s) (second term)))
              s))
   :facts (fn [s item] {:cursor (= item (:at s))})})

(def cursor "A cursor down a list." (cursor-along :vertical))

;; ── marks: the chosen items ─────────────────────────────────────────

(defn marks-by
  "The marks fold. `mode` is :one (Enter marks the cursor's item, replacing),
   :many (Enter toggles it) or :follow (the mark follows the cursor: tabs)."
  [mode]
  {:state {:marked #{} :out []}
   :keys  {"Enter" [:mark] " " [:mark]}
   :step  (fn [s items term]
            (let [op (first term) at (:at s)]
              (cond
                (and (= op :mark) (some? at))
                (let [marked (:marked s)
                      next (if (= mode :many)
                             (if (contains? marked at) (disj marked at) (conj marked at))
                             #{at})]
                  (if (= next marked) s (assoc s :marked next :out (conj (:out s) [:commit at]))))

                (and (= op :move) (= mode :follow) (some? at) (not (contains? (:marked s) at)))
                (assoc s :marked #{at} :out (conj (:out s) [:commit at]))

                :else s)))
   :facts (fn [s item] {:selected (contains? (:marked s) item)})})

(def marks "One chosen item, chosen with Enter." (marks-by :one))

;; ── typeahead: move the cursor by prefix ────────────────────────────

(def typeahead
  {:state {:typed ""}
   :keys  {}
   :step  (fn [s items term]
            (cond
              (= :type (first term))
              (let [typed (str (:typed s) (lower-case (second term)))
                    hit (first (filter (fn [i] (starts-with? (lower-case (str i)) typed)) items))]
                (assoc s :typed typed :at (or hit (:at s))))
              (= :move (first term)) (assoc s :typed "")
              :else s))
   :facts (fn [s item] {})})

;; ── layer: something that opens over the page and closes again ──────

(def layer
  {:state {:open false}
   :keys  {"Escape" [:close]}
   :step  (fn [s items term]
            (let [op (first term)]
              (cond (= op :open) (assoc s :open true)
                    (= op :close) (assoc s :open false)
                    (= op :toggle) (assoc s :open (not (:open s)))
                    ;; choosing an item is what a popup was opened for
                    (and (= op :mark) (:open s)) (assoc s :open false)
                    :else s)))
   :facts (fn [s item] {:open (:open s)})})

;; ── composition ─────────────────────────────────────────────────────

(defn fold+
  "Compose folds: states merge, key maps merge (earlier folds win a key),
   steps run in order, facts union."
  [& folds]
  {:state (apply merge (map :state folds))
   :keys  (apply merge (reverse (map :keys folds)))
   :step  (fn [s items term] (reduce (fn [acc f] ((:step f) acc items term)) s folds))
   :facts (fn [s item] (apply merge (map (fn [f] ((:facts f) s item)) folds)))})

(defn term-for
  "Gesture → term. A term passes through; a known key maps; one printable key is typing."
  [fold g]
  (cond (vector? g) g
        (some? (get (:keys fold) g)) (get (:keys fold) g)
        (= 1 (count g)) [:type g]
        :else nil))

(defn step
  "One gesture applied to a state."
  [fold items state g]
  (let [term (term-for fold g)] (if term ((:step fold) state items term) state)))

(defn play
  "Fold a sequence of gestures into a state."
  [fold items gestures]
  (reduce (fn [s g] (step fold items s g)) (:state fold) gestures))

;; ── drag: a pointer path mapped into a value space ──────────────────
;;
;; A SPACE says which values exist. Pointer and keyboard are two gestures into
;; the same space: `locate` maps a position, `nudge` steps by a key. So a
;; slider, a splitter and a reorder differ only in their space.

(defn track "Values lo..hi by step: a slider, a splitter, a scrubber."
  [lo hi step] {:kind :track :lo lo :hi hi :step step})

(defn slots "n ordinal places: a reorder, a tab strip."
  [n] {:kind :slots :lo 0 :hi (dec n) :step 1})

(defn locate
  "A pointer position → a value. `geom` is {:start px :length px} of the part."
  [space geom p]
  (let [lo (:lo space) hi (:hi space) step (:step space) len (:length geom)
        t (clamp 0 len (- p (:start geom)))]
    (if (= :slots (:kind space))
      (clamp lo hi (quot (* t (inc hi)) len))
      (let [raw (quot (* t (- hi lo)) len)
            snapped (* step (quot (+ raw (quot step 2)) step))]
        (clamp lo hi (+ lo snapped))))))

(defn nudge
  "A key → the neighbouring value in the same space."
  [space v k]
  (let [lo (:lo space) hi (:hi space) step (:step space)]
    (cond (or (= k "ArrowRight") (= k "ArrowUp")) (min hi (+ v step))
          (or (= k "ArrowLeft") (= k "ArrowDown")) (max lo (- v step))
          (= k "Home") lo
          (= k "End") hi
          :else v)))

(def threshold "Pixels a press may wander before it is a drag." 3)

(defn- settle [s v]
  (let [rest-state (assoc s :draft nil :origin nil :phase :idle)]
    (if (= v (:value s))
      rest-state
      (assoc rest-state :value v :out (conj (:out s) [:commit v])))))

(defn drag-step [space geom s term]
  (let [op (first term) arg (second term) phase (:phase s)]
    (cond
      (= op :down)
      (if (= phase :idle) (assoc s :phase :pressed :origin arg) s)

      (= op :move)
      (cond (and (= phase :pressed) (>= (distance arg (:origin s)) threshold))
            (assoc s :phase :dragging :draft (locate space geom arg))
            (= phase :dragging) (assoc s :draft (locate space geom arg))
            :else s)

      (= op :up)
      (cond (= phase :dragging) (settle s (:draft s))
            (= phase :pressed) (if (= :track (:kind space))
                                 (settle s (locate space geom (:origin s)))
                                 (assoc s :origin nil :phase :idle))
            :else s)

      (= op :cancel) (assoc s :draft nil :origin nil :phase :idle)

      (= op :nudge) (if (= phase :idle) (settle s (nudge space (:value s) arg)) s)

      :else s)))

(defn drag
  "The drag fold over `space`, for a part laid out at `geom`, starting at `v`.
   :draft is the value being tried; :out collects the terms the part emits."
  [space geom v]
  {:state {:value v :draft nil :origin nil :phase :idle :out []}
   :keys  {"Escape" [:cancel]
           "ArrowRight" [:nudge "ArrowRight"] "ArrowLeft" [:nudge "ArrowLeft"]
           "ArrowUp" [:nudge "ArrowUp"] "ArrowDown" [:nudge "ArrowDown"]
           "Home" [:nudge "Home"] "End" [:nudge "End"]}
   :step  (fn [s items term] (drag-step space geom s term))
   :facts (fn [s item] {:dragging (= :dragging (:phase s))
                        :value (if (nil? (:draft s)) (:value s) (:draft s))})})

(defn move-item
  "A reorder's commit, applied to its collection."
  [xs from to]
  (let [x (nth xs from)
        without (into [] (concat (take from xs) (drop (inc from) xs)))]
    (into [] (concat (take to without) [x] (drop to without)))))

;; ── a fold as data ──────────────────────────────────────────────────
;;
;; The closed vocabulary a part may carry to the page. Each entry is a vector
;; whose head names a fold; `make` is the only reader, here and in fold.js.
;;
;;   [:cursor]  [:cursor :horizontal]
;;   [:marks]   [:marks :many]   [:marks :follow]
;;   [:typeahead]
;;   [:layer]
;;   [:drag {:kind :track :lo 0 :hi 100 :step 5} value]
;;   [:cursor :grid 7]   a cursor over rows of seven (a month)
;;
;; And behaviors the page host alone runs, because they read what only a page
;; has (where a pointer is over which box, the text of what is shown):
;;
;;   [:filter]   a field narrows the items to those it matches, in order
;;   [:drop]     an item is carried to a place that accepts it
;;   [:reorder]  an item is carried to a new position among its siblings
;;   [:dialog]   a modal surface, opened by a press or a shortcut
;;   [:toast]    a message that leaves on its own unless it is being read
;;
;; `make` leaves these out of the modelled fold; their results reach the
;; server as an ordinary term, so the server's checks are the same. They are
;; modelled here when placement by proof compiles the page from Enchant.

(def host-behaviors #{:filter :drop :reorder :carry :receptor :dialog :toast})

(def vocabulary #{:cursor :marks :typeahead :layer :drag :filter :drop :reorder :carry :receptor :dialog :toast})

(defn check-spec!
  "Return `spec`, or throw naming the entry that is not in the vocabulary."
  [spec]
  (doseq [e spec]
    (when-not (and (vector? e) (contains? vocabulary (first e)))
      (throw (str "ui.behavior.interaction: " (pr-str e) " is not a fold; the vocabulary is "
                  (pr-str (vec (sort (map name vocabulary))))))))
  spec)

(defn- make-one [e]
  (let [head (first e)]
    ;; a grid cursor is modelled as its reading order; the page adds rows
    (cond (= head :cursor) (cursor-along (if (= :horizontal (second e)) :horizontal :vertical))
          (= head :marks) (marks-by (or (second e) :one))
          (= head :typeahead) typeahead
          (= head :layer) layer
          :else (drag (nth e 1) {:start 0 :length 100} (if (> (count e) 2) (nth e 2) (:lo (nth e 1)))))))

(defn make
  "The fold a spec denotes."
  [spec]
  (apply fold+ (map make-one (filter (fn [e] (not (contains? host-behaviors (first e)))) (check-spec! spec)))))

;; ── a sweep every host must agree on ────────────────────────────────
;;
;; Every gesture sequence up to `max-len` over nine terms, folded into one
;; checksum. BEAM, the compiled module and the page host (fold.js) must print
;; the same pair, or one of them is not the same behavior.

(def ^:private sweep-slider (drag (track 0 100 5) {:start 20 :length 200} 20))

(def trace-alphabet
  [[:down 30] [:down 150] [:move 31] [:move 90] [:move 400] [:up] [:cancel]
   [:nudge "ArrowRight"] [:nudge "Home"]])

(defn- digits [n len]
  (loop [i 0 n n acc []]
    (if (= i len) acc (recur (inc i) (quot n 9) (into [(modulo n 9)] acc)))))

(defn- power [b e]
  (loop [i 0 acc 1] (if (= i e) acc (recur (inc i) (* acc b)))))

(defn- trace-code [s]
  (+ (:value s)
     (* 7 (count (:out s)))
     (* 3 (cond (= :idle (:phase s)) 0 (= :pressed (:phase s)) 1 :else 2))
     (if (nil? (:draft s)) 0 (:draft s))))

(defn sweep
  "[sequences checksum] over every drag sequence of length 0..max-len."
  [max-len]
  (loop [len 0 n 0 acc 0 seen 0]
    (cond (> len max-len) [seen acc]
          (= n (power 9 len)) (recur (inc len) 0 acc seen)
          :else (let [s (play sweep-slider nil (map (fn [c] (nth trace-alphabet c)) (digits n len)))]
                  (recur len (inc n) (modulo (+ (* acc 31) (trace-code s)) 1000003) (inc seen))))))

(def people ["Ada Lovelace" "Grace Hopper" "Katherine Johnson" "Margaret Hamilton"])

(defn script
  "One listbox script and one drag script, as a vector with one printed form:
   the string every host must agree on (with `sweep`)."
  []
  (let [l (play (make [[:cursor] [:marks] [:typeahead]]) people ["ArrowDown" "ArrowDown" "k" "Enter" "ArrowDown"])
        s (play sweep-slider nil [[:down 60] [:move 61] [:move 149] [:up] "ArrowRight" [:down 30] [:move 200] "Escape"])
        r (play (drag (slots 5) {:start 0 :length 200} 1) nil [[:down 50] [:move 170] [:up]])
        t (play (make [[:cursor :horizontal] [:marks :follow]]) ["a" "b" "c"] ["ArrowRight" "ArrowRight" "ArrowLeft"])]
    [(:at l) (first (:marked l)) (:typed l)
     (:value s) (count (:out s)) (name (:phase s))
     (:value r) (move-item ["a" "b" "c" "d" "e"] 1 (:value r))
     (:at t) (first (:marked t)) (count (:out t))]))
