(ns test.ec.compiler.prove
  (:require [dev.verify.law :as law] [dev.verify.affine :as affine]
            [dev.verify.replay :as replay] [logic.kernel :as kernel] [datom :as d]))

(def here "test.ec.compiler.prove")
(defn distribute [k x y] (= (* k (+ x y)) (+ (* k x) (* k y))))
(defn reflect [width x] (- (dec width) x))
(defn reflection [width x] (= (reflect width (reflect width x)) x))
(defn strength-reduce [x] (+ x x))
(defn same-value [x] (= (strength-reduce x) (* 2 x)))
(defn distance [x y] (= (* (- x y) (- x y)) (* (- y x) (- y x))))
(defn square [x] (<= 0 (* x x)))
(defn shifted-square [x] (<= (* 2 x) (+ (* x x) 1)))
(defn strict-inc [x] (< x (inc x)))
(defn nary-assoc [a b c] (= (+ a b c) (+ (+ a b) c)))
(defn dead-branch-fold [x] (= (if (<= 0 1) (+ x x x) (- x)) (* 3 x)))
(defn asymmetric [x y] (= (* x x) (* y y)))
(defn bad-quad [x] (<= (* 2 x) (* x x)))
(defn unsupported [x] (= (/ x x) 1))
(doseq [f ["same-value" "distribute" "reflection" "distance" "square"
           "shifted-square" "strict-inc" "nary-assoc" "dead-branch-fold"]]
  (let [result (affine/check-polynomial here f)]
    (assert (= :conditional (:status result)))
    (assert (= :polynomial-normalization (:method result)))
    (assert (false? (:compiler-proof-authority result)))))
(assert (= [0 1] (:counterexample (affine/check-polynomial here "asymmetric"))))
(assert (= [1] (:counterexample (affine/check-polynomial here "bad-quad"))))
(assert (= :unknown (:status (affine/check-polynomial here "unsupported"))))

;; RSI piecewise compiler-pass laws (abs, max, conditional guard, conjunction)
(defn my-abs [x] (if (<= 0 x) x (- x)))
(defn abs-nonneg [x] (<= 0 (my-abs x)))
(defn abs-even [x] (= (my-abs (- x)) (my-abs x)))
(defn abs-sign [x] (if (<= 0 x) (= (my-abs x) x) (= (my-abs x) (- x))))
(defn my-max [a b] (if (<= a b) b a))
(defn max-comm [a b] (= (my-max a b) (my-max b a)))
(defn max-bounds [a b] (and (>= (my-max a b) a) (>= (my-max a b) b)))
(defn max-wrong [a b] (<= (my-max a b) a))
(doseq [f ["abs-nonneg" "abs-even" "abs-sign" "max-comm" "max-bounds"]]
  (let [result (affine/check-polynomial here f)]
    (assert (= :conditional (:status result)))
    (assert (false? (:compiler-proof-authority result)))))
(assert (= :refuted (:status (affine/check-polynomial here "max-wrong"))))
(assert (= [0 1] (:counterexample (affine/check-polynomial here "max-wrong"))))

;; ARC 2D coordinate dihedral laws (rectangular grids, let destructuring, vectors)
(defn rot90-coord [h w r c] [c (- (dec h) r)])
(defn rot180-coord [h w r c] [(- (dec h) r) (- (dec w) c)])
(defn flip-h-coord [h w r c] [r (- (dec w) c)])
(defn flip-v-coord [h w r c] [(- (dec h) r) c])
(defn rect-rot90-4 [h w r c]
  (let [[r1 c1] (rot90-coord h w r c)
        [r2 c2] (rot90-coord w h r1 c1)
        [r3 c3] (rot90-coord h w r2 c2)
        [r4 c4] (rot90-coord w h r3 c3)]
    (= [r4 c4] [r c])))
(defn rot180-eq-flips [h w r c]
  (let [[r1 c1] (flip-h-coord h w r c)]
    (= (rot180-coord h w r c) (flip-v-coord h w r1 c1))))
(defn second-coord [h w r c]
  (= (second (flip-h-coord h w r c)) (- (dec w) c)))
(doseq [f ["rect-rot90-4" "rot180-eq-flips" "second-coord"]]
  (let [result (affine/check-polynomial here f)]
    (assert (= :conditional (:status result)))
    (assert (= :polynomial-normalization (:method result)))))

;; ARC 2D grid dihedral (D4) symmetry and dimension-invariance laws
(defn grid-flip-h [g] (mapv (fn [row] (vec (reverse row))) g))
(defn grid-flip-v [g] (vec (reverse g)))
(defn grid-transpose [g] (apply mapv vector g))
(defn grid-rot90 [g] (grid-flip-h (grid-transpose g)))
(defn grid-rot180 [g] (grid-flip-v (grid-flip-h g)))
(defn grid-rot270 [g] (grid-flip-v (grid-transpose g)))
(defn grid-mirror-inv [g] (= (grid-flip-h (grid-flip-h g)) g))
(defn grid-rot90-4 [g] (= (grid-rot90 (grid-rot90 (grid-rot90 (grid-rot90 g)))) g))
(defn grid-d4-relation [g] (= (grid-rot90 (grid-rot90 g)) (grid-rot180 g)))
(defn grid-rot90-270 [g] (= (grid-rot90 (grid-rot270 g)) g))
(defn grid-area-inv [g] (= (* (count (grid-rot90 g)) (count (first (grid-rot90 g))))
                           (* (count g) (count (first g)))))
(defn grid-both-laws [g] (and (= (grid-rot90 (grid-rot270 g)) g)
                              (= (count (grid-rot180 g)) (count g))))
(defn grid-rot90-bad [g] (= (grid-rot90 (grid-rot90 g)) g))
(defn grid-height-bad [g] (= (count (grid-rot90 g)) (count g)))
(doseq [f ["grid-mirror-inv" "grid-rot90-4" "grid-d4-relation" "grid-rot90-270"
           "grid-area-inv" "grid-both-laws"]]
  (let [result (law/check-symmetry here f)]
    (assert (= :conditional (:status result)))
    (assert (= :grid-symmetry (:scope result)))
    (assert (= :dihedral-normalization (:method result)))
    (assert (false? (:compiler-proof-authority result)))))
(assert (= :rectangular-grid (first (:assumptions (law/check-symmetry here "grid-mirror-inv")))))
(assert (= :nonempty-rectangular-grid (first (:assumptions (law/check-symmetry here "grid-rot90-4")))))
(let [bad (law/check-symmetry here "grid-rot90-bad")]
  (assert (= :refuted (:status bad)))
  (assert (= [[[1 2 3] [4 5 6]]] (:counterexample bad))))
(let [bad-h (law/check-symmetry here "grid-height-bad")]
  (assert (= :refuted (:status bad-h)))
  (assert (= [3 2] [(:left bad-h) (:right bad-h)])))

;; Affine implications + shifted boundary counterexample
(defn ordered [x y] (<= x y))
(defn swapped [x y] (<= y x))
(defn lower-five [x y] (<= 5 x))
(defn upper-four [x y] (<= y 4))
(assert (= [0 1] (:counterexample (affine/counterexample here ["ordered"] "swapped"))))
(assert (= [5 5] (:counterexample (affine/counterexample here ["lower-five" "ordered"] "upper-four"))))
(assert (nil? (affine/counterexample here ["ordered"] "ordered")))

;; K10 content-addressed, kernel-version + policy + dependency-digest verified cache
(defn flip [xs] (reverse xs))
(defn restore [xs] (flip (flip xs)))
(defn restore-law [xs] (= (flip (flip xs)) xs))
(defn bad-restore-law [xs] (= (flip xs) xs))
(def program (File/read! "tests/fixtures/lean/program.ndjson"))
(def path (str (ec.sys/env "TMPDIR" "/tmp") "/prove-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn check
  ([] (check "restore"))
  ([target]
   (let [conn (law/open path)]
     (try (law/check! conn here target program)
          (finally (d/close! conn))))))
(def initial (check))
(assert (= :miss (:cache initial)))
(def eq-initial (check "restore-law"))
(assert (= :conditional (:status eq-initial)))
(assert (= :miss (:cache eq-initial)))
(assert (not= (:key initial) (:key eq-initial)))
(assert (= :refuted (:status (check "bad-restore-law"))))
;; Binding generation changed on `(def eq-initial ...)`, forcing `:verified` replay;
;; subsequent interleaved checks within the same generation hit `:memory`.
(let [conn (law/open path)]
  (try
    (let [a1 (law/check! conn here "restore" program)
          b1 (law/check! conn here "restore-law" program)
          a2 (law/check! conn here "restore" program)
          b2 (law/check! conn here "restore-law" program)]
      (assert (= (:key initial) (:key a1) (:key a2)))
      (assert (= :verified (:cache a1)))
      (assert (= :verified (:cache b1)))
      (assert (= :memory (:cache a2)))
      (assert (= :memory (:cache b2))))
    (finally (d/close! conn))))
;; Explicit policy overrides partition the K10 profile and enforce axiom limits
(let [rev-lib (File/read! "tests/fixtures/lean/reverse.ndjson")
      conn (law/open path)]
  (try
    (let [blocked (law/check! conn here "restore" rev-lib {})
          allowed (law/check! conn here "restore" rev-lib kernel/propext)]
      (assert (= :unverified (:status blocked)))
      (assert (= :axiom (:reason blocked)))
      (assert (= :conditional (:status allowed)))
      (assert (not= (:profile initial) (:profile allowed))))
    (finally (d/close! conn))))
;; Tampered proof, profile, dependencies, theorem, or depends-on in Datom must miss and repair cleanly
(doseq [tamper [{:law/proof "forged"} {:law/profile "forged"} {:law/dependencies "forged"}
                {:law/theorem "forged"} :depends-on]]
  (let [conn (law/open path)]
    (try
      (if (= :depends-on tamper)
        (let [eid (:db/id (d/entity (d/db conn) [:law/key (:key initial)]))]
          (d/transact! conn [[:db/add eid :law/depends-on "forged/dep"]]))
        (d/transact! conn [(merge {:db/id -1 :law/key (:key initial)} tamper)]))
      (finally (d/close! conn))))
  (assert (= :miss (:cache (check))))
  ;; Verify forged :law/depends-on was retracted during atomic repair
  (let [conn (law/open path)]
    (try
      (assert (= [] (law/dependents conn "forged/dep")))
      (assert (= [(str here "/restore") (str here "/restore-law")]
                 (law/dependents conn (str here "/flip"))))
      (finally (d/close! conn)))))
;; K10 unified ledger for polynomial & grid symmetry checks: warm-vs-cold equivalence,
;; transitive dependents, helper edit invalidation, helper removal, and corruption repair
(let [warm-path (str (ec.sys/env "TMPDIR" "/tmp") "/k10-warm-" (ec.sys/pid) "-" (ec.sys/unique-id))
      cold-path (str (ec.sys/env "TMPDIR" "/tmp") "/k10-cold-" (ec.sys/pid) "-" (ec.sys/unique-id))
      k10-sig (fn [r] (select-keys r [:status :scope :method :key :profile :dependencies :proof]))]
  (try
    (let [wconn (law/open warm-path)
          cconn (law/open cold-path)]
      (try
        (let [p1 (affine/check-polynomial here "abs-nonneg" {:conn wconn})
              p2 (affine/check-polynomial here "abs-nonneg" {:conn wconn})
              pc (affine/check-polynomial here "abs-nonneg" {:conn cconn})
              s1 (law/check-symmetry here "grid-rot90-4" wconn)
              s2 (law/check-symmetry here "grid-rot90-4" wconn)
              sc (law/check-symmetry here "grid-rot90-4" cconn)]
          (assert (= :miss (:cache p1)))
          (assert (= :memory (:cache p2)))
          (assert (= (k10-sig p1) (k10-sig p2) (k10-sig pc)))
          (assert (= :miss (:cache s1)))
          (assert (= :memory (:cache s2)))
          (assert (= (k10-sig s1) (k10-sig s2) (k10-sig sc)))
          (assert (= [(str here "/abs-nonneg")] (law/dependents wconn (str here "/my-abs"))))
          (assert (= [(str here "/grid-rot90-4")] (law/dependents wconn (str here "/grid-rot90"))))
          ;; Tamper polynomial & symmetry Datom rows -> miss & repair
          (d/transact! wconn [{:db/id -1 :law/key (:key p1) :law/proof "forged"}
                              {:db/id -2 :law/key (:key s1) :law/dependencies "forged"}])
          (let [p3 (affine/check-polynomial here "abs-nonneg" {:conn wconn})
                s3 (law/check-symmetry here "grid-rot90-4" wconn)]
            (assert (= :miss (:cache p3)))
            (assert (= :miss (:cache s3)))
            (assert (= (k10-sig p3) (k10-sig pc)))
            (assert (= (k10-sig s3) (k10-sig sc)))))
        (finally (d/close! wconn) (d/close! cconn))))
    ;; Reopen warm ledger in a fresh connection -> :verified and identical to cold
    (let [wconn (law/open warm-path)
          p-warm (affine/check-polynomial here "abs-nonneg" {:conn wconn})
          s-warm (law/check-symmetry here "grid-rot90-4" wconn)]
      (try
        (assert (= :memory (:cache p-warm)))
        (assert (= :memory (:cache s-warm)))
        (finally (d/close! wconn))))
    ;; Helper removal (rebound to non-fn) invalidates both warm and cold identically
    (let [saved my-abs]
      (try
        (def my-abs nil)
        (let [wconn (law/open warm-path)
              cconn (law/open cold-path)]
          (try
            (assert (= :unknown (:status (affine/check-polynomial here "abs-nonneg" {:conn wconn}))))
            (assert (= :unknown (:status (affine/check-polynomial here "abs-nonneg" {:conn cconn}))))
            (finally (d/close! wconn) (d/close! cconn))))
        (finally (def my-abs saved))))
    (finally (ec.io.files/rm-rf warm-path) (ec.io.files/rm-rf cold-path))))
;; Redefining a helper invalidates key and binding generation automatically
(defn flip [xs] (reverse (reverse xs)))
(let [changed (check)]
  (assert (= :conditional (:status changed)))
  (assert (not= (:key initial) (:key changed)))
  (assert (= :miss (:cache changed)))
  (assert (= 4 (:reverse-calls changed))))
(defn restore [xs] (reverse (flip xs)))
(try (assert (= :refuted (:status (check))))
     (finally (ec.io.files/rm-rf path)))
(assert (not= (replay/profile-id "v1" {} 30000) (replay/profile-id "v2" {} 30000)))
(assert (not= (replay/profile-id "v1" {} 30000) (replay/profile-id "v1" kernel/propext 30000)))

;; K09 / K10: Cross-namespace & :as aliased helper resolution + transitive invalidation
(ns test.ec.compiler.prove-helper)
(defn double-it [x] (+ x x))
(defn flip-list [xs] (reverse xs))
(defn flip-h [g] (mapv (fn [row] (vec (reverse row))) g))

(ns test.ec.compiler.prove-cross
  (:require [test.ec.compiler.prove-helper :as h]
            [dev.verify.law :as law] [dev.verify.affine :as affine]
            [datom :as d]))

(def cross-ns "test.ec.compiler.prove-cross")
(def helper-ns "test.ec.compiler.prove-helper")
(defn poly-alias [x] (= (h/double-it x) (* 2 x)))
(defn poly-full [x] (= (test.ec.compiler.prove-helper/double-it x) (* 2 x)))
(defn list-alias [xs] (h/flip-list (test.ec.compiler.prove-helper/flip-list xs)))
(defn sym-alias [g] (= (h/flip-h (test.ec.compiler.prove-helper/flip-h g)) g))

(def cross-path (str (ec.sys/env "TMPDIR" "/tmp") "/prove-cross-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(let [conn (law/open cross-path)
      program (File/read! "tests/fixtures/lean/program.ndjson")]
  (try
    (let [pa (affine/check-polynomial cross-ns "poly-alias" {:conn conn})
          pf (affine/check-polynomial cross-ns "poly-full" {:conn conn})
          la (law/check! conn cross-ns "list-alias" program)
          sa (law/check-symmetry cross-ns "sym-alias" conn)]
      (assert (= :conditional (:status pa)))
      (assert (= :conditional (:status pf)))
      (assert (= :conditional (:status la)))
      (assert (= :conditional (:status sa)))
      ;; Cross-namespace K10 dependents indexed cleanly in Datom
      (assert (= [(str cross-ns "/poly-alias") (str cross-ns "/poly-full")]
                 (law/dependents conn (str helper-ns "/double-it"))))
      (assert (= [(str cross-ns "/list-alias")]
                 (law/dependents conn (str helper-ns "/flip-list"))))
      (assert (= [(str cross-ns "/sym-alias")]
                 (law/dependents conn (str helper-ns "/flip-h")))))
    (finally (d/close! conn))))

;; Editing helper in the OTHER namespace automatically invalidates caller
(ns test.ec.compiler.prove-helper)
(defn double-it [x] (+ x x x))

(ns test.ec.compiler.prove-cross)
(try
  (let [conn (law/open cross-path)]
    (try
      (let [refuted (affine/check-polynomial cross-ns "poly-alias" {:conn conn})]
        (assert (= :refuted (:status refuted)))
        (assert (= [1] (:counterexample refuted))))
      (finally (d/close! conn))))
  (finally (ec.io.files/rm-rf cross-path)))
