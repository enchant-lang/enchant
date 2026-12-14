(ns ec.core.time)

(def profile :bl/half-open-integer-time-v1)

(defn instant
  "Exact integer epoch coordinate (default :millisecond; accepts :second, :millisecond, :microsecond, :nanosecond)."
  ([] (ec.core.time/unix-now :millisecond))
  ([unit] (ec.core.time/unix-now unit)))

(defn mono
  "Strictly monotonic integer coordinate for elapsed durations & deadlines (default :nanosecond)."
  ([] (ec.core.time/monotonic :nanosecond))
  ([unit] (ec.core.time/monotonic unit)))

(defn span
  "Half-open integer temporal span `[from, to)`. `to` may be nil for unbounded `[from, ∞)`.
   Throws if bounded `to < from`."
  ([from] (span from nil))
  ([from to]
   (when (and (some? from) (not (int? from)))
     (throw (ex-info "ec.core.time/span: integer :from coordinate required" {:from from :to to})))
   (when (and (some? to) (not (int? to)))
     (throw (ex-info "ec.core.time/span: integer :to coordinate required" {:from from :to to})))
   (when (and (some? from) (some? to) (< to from))
     (throw (ex-info "ec.core.time/span: reversed endpoints (to < from)" {:from from :to to})))
   {:__type :temporal-span :profile profile :from from :to to}))

(defn empty-span?
  "True iff `[from, to)` has zero width (`from == to`)."
  [s]
  (and (some? (:from s)) (some? (:to s)) (= (:from s) (:to s))))

(defn duration
  "Exact integer width `(- to from)`, or nil if unbounded."
  [s]
  (when (and (some? (:from s)) (some? (:to s)))
    (- (:to s) (:from s))))

(defn shift
  "Translate span `[from, to)` by integer `delta`."
  [s delta]
  (span (when (some? (:from s)) (+ (:from s) delta))
        (when (some? (:to s)) (+ (:to s) delta))))

(defn contains-instant?
  "True iff instant `t` lies inside half-open `[from, to)` (unbounded endpoints are open)."
  [s t]
  (let [f (:from s) to (:to s)]
    (and (or (nil? f) (<= f t))
         (or (nil? to) (< t to)))))

(defn intersects?
  "Positive-width overlap between half-open spans `a` and `b`.
   Empty spans and touching endpoints `[a, b)` & `[b, c)` do NOT intersect."
  [a b]
  (and (not (empty-span? a))
       (not (empty-span? b))
       (let [af (:from a) at (:to a) bf (:from b) bt (:to b)]
         (and (or (nil? af) (nil? bt) (< af bt))
              (or (nil? bf) (nil? at) (< bf at))))))

(defn covers?
  "Set inclusion for half-open spans: `a` covers `b`. Every span covers an empty span."
  [a b]
  (if (empty-span? b)
    true
    (let [af (:from a) at (:to a) bf (:from b) bt (:to b)]
      (and (or (nil? af) (and (some? bf) (<= af bf)))
           (or (nil? at) (and (some? bt) (<= bt at)))))))

(defn allen
  "Return the exact Allen's Interval Algebra keyword relation between two positive-width
   bounded half-open spans `a` and `b`."
  [a b]
  (let [af (:from a) at (:to a) bf (:from b) bt (:to b)]
    (when (or (nil? af) (nil? at) (nil? bf) (nil? bt) (<= at af) (<= bt bf))
      (throw (ex-info "ec.core.time/allen requires positive-width bounded spans" {:a a :b b})))
    (cond
      (< at bf) :precedes
      (= at bf) :meets
      (> af bt) :preceded-by
      (= af bt) :met-by
      (and (= af bf) (= at bt)) :equals
      (and (= af bf) (< at bt)) :starts
      (and (= af bf) (> at bt)) :started-by
      (and (> af bf) (= at bt)) :finishes
      (and (< af bf) (= at bt)) :finished-by
      (and (> af bf) (< at bt)) :during
      (and (< af bf) (> at bt)) :contains
      (and (< af bf) (> at bf) (< at bt)) :overlaps
      :else :overlapped-by)))

(defn allen?
  "True iff bounded spans `a` and `b` satisfy Allen relation `rel`."
  [rel a b]
  (= rel (allen a b)))

;; ── Bitemporal Dual-Axis Views (1:1 with `datom.time`) ─────────────────────

(defn view
  "Create a default current-state bitemporal time view."
  ([] {:filter-mode :current :basis-t nil :since-t nil :valid-at nil :valid-between nil})
  ([m] (merge {:filter-mode :current :basis-t nil :since-t nil :valid-at nil :valid-between nil} m)))

(defn as-of
  "Inclusive transaction-time upper bound `t` (answers: what did we believe at tx `t`?)."
  [v t]
  (assoc v :basis-t t :filter-mode :current :since-t nil))

(defn since
  "Exclusive transaction-time lower bound `t` (partitions history disjointly with `as-of`)."
  [v t]
  (assoc v :since-t t :filter-mode :current))

(defn valid-at
  "Valid-time point `vt` (epoch ms). Filtered BEFORE tx-time supersession (datom.time sound semantics)."
  [v vt]
  (assoc v :valid-at vt :valid-between nil))

(defn valid-between
  "Valid-time window `[from, to]` (epoch ms) — keeps facts whose valid window overlaps `[from, to]`."
  [v from to]
  (assoc v :valid-between [from to] :valid-at nil))

(defn history
  "Full assertion+retraction log, preserving any `as-of` / `since` bounds."
  [v]
  (assoc v :filter-mode :history))

(defn current? [v]
  (and (= (:filter-mode v) :current) (nil? (:since-t v))))

(defn history? [v]
  (= (:filter-mode v) :history))

(defn- fact-in-valid-window? [fact v]
  (let [vf (:valid-from fact)
        vt (:valid-to fact)]
    (cond
      (some? (:valid-at v))
      (let [q (:valid-at v)]
        (and (or (nil? vf) (<= vf q))
             (or (nil? vt) (< q vt))))

      (some? (:valid-between v))
      (let [[qfrom qto] (:valid-between v)]
        (and (or (nil? vf) (<= vf qto))
             (or (nil? vt) (> vt qfrom))))

      :else true)))

(defn filter-facts
  "Apply a bitemporal view (`as-of`, `since`, `valid-at`, `valid-between`, `history`)
   to a sequence of facts `{:e :a :v :t :added :valid-from :valid-to}` with datom.time's
   exact sound ordering: valid-time filters BEFORE tx-time supersession."
  [facts v]
  (let [basis (:basis-t v)
        since-t (:since-t v)
        ;; 1. Filter by tx-time bounds (inclusive basis-t, exclusive since-t) and valid-time FIRST
        admitted (filter (fn [f]
                           (let [t (:t f 0)]
                             (and (or (nil? basis) (<= t basis))
                                  (or (nil? since-t) (> t since-t))
                                  (fact-in-valid-window? f v))))
                         facts)]
    (if (= :history (:filter-mode v))
      (vec admitted)
      ;; 2. Reduce current assertions/retractions in tx order
      (let [live (reduce (fn [acc f]
                           (let [k [(:e f) (:a f) (:v f)]]
                             (if (= false (:added f))
                               (dissoc acc k)
                               (assoc acc k f))))
                         {}
                         (sort-by #(:t % 0) admitted))]
        (vec (vals live))))))

;; ── Pure Display-Boundary Projections ──────────────────────────────────────

(defn civil
  "Project an epoch-ms integer instant into civil UTC fields `{:year :month :day :hour :minute :second :microsecond}`."
  [ms]
  (second (ec.core.time/from-unix ms :millisecond)))

(defn iso8601
  "Project an epoch-ms integer instant into an ISO-8601 UTC string."
  [ms]
  (ec.core.time/strftime (civil ms) "%Y-%m-%dT%H:%M:%SZ"))

(defn parse-iso8601
  "Parse an ISO-8601 string into an exact epoch-ms integer instant (or nil)."
  [s]
  (let [r (ec.core.time/from-iso8601 s)]
    (when (= :ok (first r))
      (ec.core.time/to-unix (second r) :millisecond))))

(defn monotonic-time
  ([] (ec.core.time/monotonic :nanosecond))
  ([unit] (ec.core.time/monotonic unit)))
(defn utc-now [] (calendar/universal_time))
(defn system-time
  ([] (ec.core.time/unix-now :nanosecond))
  ([unit] (ec.core.time/unix-now unit)))
(defn local-now [] (calendar/local_time))
