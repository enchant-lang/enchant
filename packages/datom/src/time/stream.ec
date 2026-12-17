(ns datom.time.stream
  "Frontier 1: Time as a First-Class Zero-Write Delta Stream.

   Unifies wall-clock / logical-clock progression across:
     - Compiled DBSP views (`datom.change.dbsp.compiler/advance-time`)
     - Epistemic DBSP views (any view supporting `:advance-time-fn` or `dbsp/advance-time`)
     - Active fenced leases (`datom.lease/expired-leases` read-only detection)
     - Observation freshness windows (`{:id :expires-at :attr}`)
     - Arbitrary registered deadline sources (e.g. `rig.mesh.process` parked waiters)

   `next-deadline` computes the exact earliest upcoming millisecond across all
   registered temporal sources so a host sleeps until the exact next transition
   — zero background polling, zero tombstone writes to Datom."
  (:require [datom :as d]
            [datom.change.dbsp.compiler :as dbsp]
            [datom.lease :as lease]))

(defn make-stream
  "Create a pure zero-write temporal delta stream starting at logical clock `now`."
  ([] (make-stream (ec.core.time/unix-now :millisecond)))
  ([now]
   {:now now
    :views {}         ;; {view-id {:view v :advance-fn f :next-fn nf}}
    :observations {}  ;; {obs-id {:id ... :attr ... :expires-at ms :expired? bool}}
    :deadlines {}     ;; {dl-id {:id ... :at ms :kind kw :meta m :fired? bool}}
    :expired-leases #{} ;; #{[resource epoch] ...} already emitted
    :tick-count 0
    :last-events []}))

(defn register-view
  "Register a compiled DBSP view (or custom view with `:advance-fn` / `:next-fn`)
   under `view-id` so clock ticks automatically emit zero-write retractions."
  ([st view-id view]
   (register-view st view-id view {}))
  ([st view-id view opts]
   (let [adv-fn (or (:advance-fn opts) dbsp/advance-time)
         nxt-fn (or (:next-fn opts)
                    (fn [v]
                      (let [done (or (:expired-eids v) #{})
                            exps (keep (fn [[e t]] (when (and (int? t) (not (contains? done e))) t))
                                       (:expiries v))]
                        (when (seq exps) (apply min exps)))))]
     (assoc-in st [:views view-id] {:id view-id :view view :advance-fn adv-fn :next-fn nxt-fn}))))

(defn update-view
  "Replace the view snapshot for `view-id` (e.g. after a data transaction `advance`)."
  [st view-id view]
  (if (contains? (:views st) view-id)
    (assoc-in st [:views view-id :view] view)
    (register-view st view-id view)))

(defn unregister-view [st view-id]
  (update st :views dissoc view-id))

(defn get-view [st view-id]
  (get-in st [:views view-id :view]))

(defn register-observation
  "Track an observation freshness window `{:id ... :attr :kw :expires-at ms}`."
  [st obs-id attr expires-at]
  (let [already-exp? (and (int? expires-at) (<= expires-at (:now st)))]
    (assoc-in st [:observations obs-id]
              {:id obs-id :attr attr :expires-at expires-at :expired? already-exp?})))

(defn register-deadline
  "Register a one-shot temporal deadline `{:id dl-id :at ms :kind kw :meta map}`
   (for example a parked `rig.mesh.process` waiter or TTL trigger)."
  ([st dl-id at-ms kind] (register-deadline st dl-id at-ms kind {}))
  ([st dl-id at-ms kind meta]
   (assoc-in st [:deadlines dl-id]
             {:id dl-id :at at-ms :kind kind :meta meta :fired? false})))

(defn cancel-deadline [st dl-id]
  (update st :deadlines dissoc dl-id))

(defn next-deadline
  "Compute the exact earliest upcoming millisecond across all registered views,
   observations, deadlines, and optional immutable `db`'s active `:lease/expires-at`
   entities. Returns `nil` when nothing is scheduled to expire."
  ([st] (next-deadline st nil))
  ([st db]
   (let [now (:now st)
         view-ts (keep (fn [[_ {:keys [view next-fn]}]]
                         (when-let [t (next-fn view)]
                           (when (> t now) t)))
                       (:views st))
         obs-ts (keep (fn [[_ o]]
                        (when (and (not (:expired? o)) (int? (:expires-at o)))
                          (:expires-at o)))
                      (:observations st))
         dl-ts (keep (fn [[_ dl]]
                       (when (and (not (:fired? dl)) (int? (:at dl)))
                         (:at dl)))
                     (:deadlines st))
         lease-ts (when db
                    (keep (fn [eid]
                            (let [m (d/pull db [:lease/state :lease/expires-at] eid)]
                              (when (and (= :active (:lease/state m))
                                         (int? (:lease/expires-at m))
                                         (> (:lease/expires-at m) now))
                                (:lease/expires-at m))))
                          (d/eids-by db :lease/state :active)))
         all-ts (concat view-ts obs-ts dl-ts lease-ts)]
     (when (seq all-ts)
       (apply min all-ts)))))

(defn tick
  "Advance the temporal delta stream from `(:now st)` to `now` WITHOUT writing
   anything to Datom.

   Propagates `now` across:
     1. Every registered DBSP / Epistemic view -> emits `:view-retracted` events
        with `:removed` rows and `:stats` when anything changed.
     2. Every registered observation freshness window -> emits `:observation-expired`.
     3. Every registered deadline <= `now` -> emits `:deadline-due` once.
     4. Optional immutable `db`'s newly expired active leases -> emits `:lease-expired`.

   Returns `{:state next-st :now now :events [...] :next-deadline ms-or-nil}`."
  ([st now] (tick st now nil))
  ([st now db]
   (when-not (int? now)
     (throw (ex-info "datom.time.stream/tick requires an integer ms timestamp" {:now now})))
   (when (< now (:now st))
     (throw (ex-info "Time stream cannot move backwards"
                     {:kind :clock-regression :current (:now st) :given now})))
   (let [;; 1. Advance all views (zero-write synthetic -1 deltas!)
         [views2 view-evs]
         (reduce-kv
           (fn [[vs evs] vid {:keys [view advance-fn] :as entry}]
             (let [v2 (advance-fn view now)
                   changed? (or (seq (:removed v2)) (seq (:added v2))
                                (seq (:newly-unknown v2)))]
               [(assoc vs vid (assoc entry :view v2))
                (if changed?
                  (conj evs {:kind :view-retracted
                             :view-id vid
                             :at now
                             :removed (:removed v2)
                             :added (:added v2)
                             :newly-unknown (:newly-unknown v2)
                             :stats (:stats v2)})
                  evs)]))
           [{} []]
           (:views st))
         ;; 2. Advance observation freshness windows
         [obs2 obs-evs]
         (reduce-kv
           (fn [[os evs] oid o]
             (if (and (not (:expired? o)) (int? (:expires-at o)) (<= (:expires-at o) now))
               [(assoc os oid (assoc o :expired? true))
                (conj evs {:kind :observation-expired
                           :obs-id oid
                           :attr (:attr o)
                           :expired-at (:expires-at o)
                           :at now})]
               [(assoc os oid o) evs]))
           [{} []]
           (:observations st))
         ;; 3. Fire due one-shot deadlines
         [dls2 dl-evs]
         (reduce-kv
           (fn [[ds evs] did dl]
             (if (and (not (:fired? dl)) (int? (:at dl)) (<= (:at dl) now))
               [(assoc ds did (assoc dl :fired? true :fired-at now))
                (conj evs {:kind :deadline-due
                           :deadline-id did
                           :deadline-kind (:kind dl)
                           :scheduled-at (:at dl)
                           :meta (:meta dl)
                           :at now})]
               [(assoc ds did dl) evs]))
           [{} []]
           (:deadlines st))
         ;; 4. Detect newly expired active leases in immutable db (zero-write!)
         [seen-leases lease-evs]
         (if db
           (reduce
             (fn [[seen evs] l]
               (let [lk [(:resource l) (:epoch l)]]
                 (if (contains? seen lk)
                   [seen evs]
                   [(conj seen lk)
                    (conj evs {:kind :lease-expired
                               :resource (:resource l)
                               :owner (:owner l)
                               :epoch (:epoch l)
                               :expires-at (:expires-at l)
                               :at now})])))
             [(:expired-leases st) []]
             (lease/expired-leases db now))
           [(:expired-leases st) []])
         all-evs (vec (concat view-evs obs-evs dl-evs lease-evs))
         st2 (assoc st
                    :now now
                    :views views2
                    :observations obs2
                    :deadlines dls2
                    :expired-leases seen-leases
                    :tick-count (inc (:tick-count st))
                    :last-events all-evs)]
     {:state st2
      :now now
      :events all-evs
      :next-deadline (next-deadline st2 db)})))

(defn step-next
  "Fast-forward directly to `(next-deadline st db)` and emit its zero-write
   temporal deltas (useful for deterministic simulation and event-driven hosts).
   Returns `nil` if no upcoming deadline exists."
  ([st] (step-next st nil))
  ([st db]
   (when-let [t (next-deadline st db)]
     (tick st t db))))
