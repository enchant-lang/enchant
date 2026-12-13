;; lab.check — find a counterexample, then make it small.
;;
;; A property is a function of a generated argument vector that returns true
;; when the arguments satisfy it. `forall` draws values from a seeded generator,
;; and on the first failure shrinks that value to a minimal witness.
;; The same seed always yields the same cases, so a refutation replays.

(ns lab.check)

;; ── seeded randomness ───────────────────────────────────────────────

(defn- step [seed] (mod (+ (* seed 1103515245) 12345) 2147483648))

(defn rng [seed] (atom (step (+ 1 seed))))

(defn draw!
  "An integer in [0, n)."
  [r n]
  (mod (quot (swap! r step) 16) n))

(defn pick! [r xs] (nth xs (draw! r (count xs))))

;; ── awkward values ──────────────────────────────────────────────────
;;
;; The pool leans on the places runtimes disagree: numeric tower edges,
;; names that collide across types, metadata, and collections whose
;; equality depends on contents rather than size or order.

(def scalars
  [0 1 -1 2 1.0 -0.0 0.0 2147483648 -7 0.5
   nil true false :a :b :nil :true 'a 'b
   "" "a" "b" "nil" "a b" "élan" "日本" "aaaaaa"])

(declare value!)

(defn- coll! [r size]
  (let [n (draw! r 3)
        xs (vec (repeatedly n #(value! r (dec size))))]
    (case (int (draw! r 6))
      0 xs
      1 (apply list xs)
      2 (set xs)
      3 (zipmap (repeatedly n #(value! r 0)) xs)
      4 {(pick! r [:a :b 'a "a" 1]) (value! r (dec size))}
      5 (with-meta xs {:tag (pick! r [:x :y])}))))

(defn value!
  "A random value no deeper than `size`."
  [r size]
  (if (or (<= size 0) (< (draw! r 10) 5))
    (pick! r scalars)
    (coll! r size)))

;; ── shrinking ───────────────────────────────────────────────────────

(defn- drop-nth [v i] (vec (concat (subvec v 0 i) (subvec v (inc i)))))

(defn shrinks
  "Strictly smaller candidates for `x`, simplest first."
  [x]
  (cond
    (map? x) (let [es (vec x)]
               (concat (map #(into {} (drop-nth es %)) (range (count es)))
                       (for [[k v] es s (shrinks v)] (assoc x k s))))
    (set? x) (map #(disj x %) x)
    (or (vector? x) (seq? x))
    (let [v (vec x) back (if (vector? x) identity #(apply list %))]
      (concat (map #(back (drop-nth v %)) (range (count v)))
              (for [i (range (count v)) s (shrinks (nth v i))] (back (assoc v i s)))))
    (and (int? x) (not= x 0)) [0 (quot x 2)]
    (and (string? x) (pos? (count x))) [""]
    :else []))

(defn- shrink-args
  "Smaller argument vectors: one argument shrunk, the count kept."
  [args]
  (for [i (range (count args)) s (shrinks (nth args i))] (assoc args i s)))

(defn shrink
  "Greedily replace the argument vector `args` by a smaller one that still
   fails `ok?`."
  [ok? args]
  (loop [x args budget 200]
    (let [smaller (when (pos? budget)
                    (first (filter #(not (ok? %)) (take 64 (shrink-args x)))))]
      (if (some? smaller) (recur smaller (dec budget)) x))))

(defn holds? [prop x]
  (try (boolean (prop x)) (catch _ false)))

(defn forall
  "Check `prop` on the retained `examples`, then on `n` values from `gen`
   (a fn of a rng). Returns {:verdict :checked :cases n} or
   {:verdict :refuted :witness w :seed s}. A witness, once found, belongs
   in `examples`: it is the regression test the refutation earned."
  [{:keys [gen prop n seed examples] :or {n 300 seed 1}}]
  (let [r (rng seed)
        known (first (remove #(holds? prop %) examples))]
    (if (some? known)
      {:verdict :refuted :case :example :seed seed :raw known :witness known}
     (loop [i 0]
      (if (= i n)
        {:verdict :checked :cases n :seed seed}
        (let [x (gen r)]
          (if (holds? prop x)
            (recur (inc i))
            {:verdict :refuted :case i :seed seed :raw x
             :witness (shrink #(holds? prop %) x)})))))))

(defn show
  "pr-str that keeps metadata visible, since equality ignores it and a
   native order might not."
  [x]
  (let [m (meta x)
        body (cond
               (map? x) (str "{" (apply str (interpose ", " (map (fn [[k v]] (str (show k) " " (show v))) x))) "}")
               (set? x) (str "#{" (apply str (interpose " " (map show x))) "}")
               (vector? x) (str "[" (apply str (interpose " " (map show x))) "]")
               (seq? x) (str "(" (apply str (interpose " " (map show x))) ")")
               :else (pr-str x))]
    (if (and m (not= {} m)) (str "^" (pr-str m) " " body) body)))
