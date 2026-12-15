;; rig.native.core — The whole lifecycle rule as one pure function.
;;
;; A world is {:want {k spec} :is {k state} :now ms}.
;;   :want  what should exist            (written by people)
;;   :is    what is known to exist       (written only by `step`)
;; `step` takes a world and one event and returns the next world plus the
;; actions someone else must perform. It never touches a process, a clock,
;; a file or a database, so the same function runs live, under a seeded
;; simulator and (as a model) under a prover.

(ns ^:native rig.native.core
  "Pure reconciler: (step world event) -> {:world w :do [action ...]}."
  (:require [clojure.string :as str]))

(def MAX-RESTARTS 5)
(def STABLE-MS 10000)

;; ── Blueprint ────────────────────────────────────────────────────────────────

(defn- skey [k] (pr-str k))

(defn canon [v]
  (cond
    (map? v) (str "{" (str/join " " (map (fn [k] (str (canon k) " " (canon (get v k))))
                                         (sort-by skey (keys v)))) "}")
    (vector? v) (str "[" (str/join " " (map canon v)) "]")
    (set? v) (str "#{" (str/join " " (sort (map canon v))) "}")
    :else (pr-str v)))

(defn spec-hash
  "Content hash of one component spec. Specs name code by symbol, so the hash
   covers everything that decides how the component runs."
  [spec]
  (subs (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (canon spec))) 0 16))

(defn normalize
  "Turn a blueprint {k spec} into the :want map: sorted :needs and a :hash."
  [blueprint]
  (reduce (fn [acc k]
            (let [raw (get blueprint k)
                  spec (assoc raw
                              :kind (or (:kind raw) :value)
                              :needs (vec (sort-by skey (or (:needs raw) []))))]
              (assoc acc k (assoc spec :hash (spec-hash spec)))))
          {}
          (keys blueprint)))

(defn- order-by-needs
  "Keys of `graph` ({k [need ...]}) with every need before its dependents.
   Keys caught in a cycle come last, in name order."
  [graph]
  (loop [left (vec (sort-by skey (keys graph)))
         done #{}
         out []]
    (if (empty? left)
      out
      (let [ready (filterv (fn [k] (every? (fn [n] (or (contains? done n) (not (contains? graph n))))
                                           (get graph k)))
                           left)]
        (if (empty? ready)
          (into out left)
          (recur (filterv (fn [k] (not (contains? (set ready) k))) left)
                 (into done ready)
                 (into out ready)))))))

(defn problems
  "Reasons a :want map must be refused. Empty means it may be committed.
   `limits` may carry {:memory bytes}."
  ([want] (problems want {}))
  ([want limits]
   (let [ks (sort-by skey (keys want))
         missing (for [k ks n (:needs (get want k)) :when (not (contains? want n))]
                   {:problem :missing-need :key k :need n})
         graph (reduce (fn [g k] (assoc g k (:needs (get want k)))) {} ks)
         ordered (order-by-needs graph)
         placed (loop [todo ordered seen #{} bad []]
                  (if (empty? todo)
                    bad
                    (let [k (first todo)
                          ok? (every? (fn [n] (or (contains? seen n) (not (contains? want n))))
                                      (get graph k))]
                      (recur (rest todo) (conj seen k) (if ok? bad (conj bad k))))))
         cycle (when (seq placed) [{:problem :cycle :keys (vec placed)}])
         by-port (reduce (fn [m k]
                           (reduce (fn [m2 p] (assoc m2 p (conj (get m2 p []) k)))
                                   m (or (:ports (get want k)) [])))
                         {} ks)
         clashes (for [p (sort (keys by-port)) :when (> (count (get by-port p)) 1)]
                   {:problem :port-clash :port p :keys (get by-port p)})
         total (reduce + 0 (map (fn [k] (or (:memory (get want k)) 0)) ks))
         over (when (and (:memory limits) (> total (:memory limits)))
                [{:problem :memory-over :wanted total :limit (:memory limits)}])]
     (vec (concat missing cycle clashes over)))))

;; ── Derived facts ────────────────────────────────────────────────────────────

(defn- status [world k] (get-in world [:is k :status] :down))

(defn- live? [st] (contains? #{:up :starting :stopping} st))

(defn- graph-of
  "Needs of every known key: what it runs with if it runs, else what it wants."
  [world]
  (let [ks (into (set (keys (:want world))) (keys (:is world)))]
    (reduce (fn [g k]
              (assoc g k (if (live? (status world k))
                           (get-in world [:is k :needs] [])
                           (get-in world [:want k :needs] []))))
            {} ks)))

(defn stale
  "The set of running components that must come down: no longer wanted,
   wanted differently, or standing on a need that is down, restarted or stale."
  [world]
  (reduce (fn [acc k]
            (let [is (get-in world [:is k])
                  st (:status is)]
              (if (and (contains? #{:up :starting} st)
                       (or (not (contains? (:want world) k))
                           (not= (:hash is) (get-in world [:want k :hash]))
                           (some (fn [n] (or (not= :up (status world n))
                                             (not= (get-in world [:is n :gen]) (get (:deps is) n))
                                             (contains? acc n)))
                                 (:needs is))))
                (conj acc k)
                acc)))
          #{}
          (order-by-needs (graph-of world))))

(defn- dependents-live?
  [world k]
  (some (fn [d] (and (live? (status world d))
                     (some (fn [n] (= n k)) (get-in world [:is d :needs]))))
        (keys (:is world))))

;; ── Settling ─────────────────────────────────────────────────────────────────

(def START-MS 5000)
(def STOP-MS 5000)

(defn- overdue
  "Orders whose answer never came. Nothing is assumed about them: a start
   that did not answer is stopped, and a stop that did not answer is asked
   again, until the machine confirms the component is gone."
  [world]
  (let [now (:now world)]
    (reduce (fn [acc k]
              (let [is (get-in (:world acc) [:is k])]
                (if (and (contains? #{:starting :stopping} (:status is))
                         (<= (or (:deadline is) now) now))
                  {:world (assoc-in (:world acc) [:is k]
                                    (assoc is :status :stopping
                                           :lost (or (:lost is) (= :starting (:status is)))
                                           :deadline (+ now (or (:stop-ms is) STOP-MS))))
                   :do (conj (:do acc) {:do :stop :key k :gen (:gen is) :force true})}
                  acc)))
            {:world world :do []}
            (sort-by skey (keys (:is world))))))

(defn- settle
  "Close as much of the gap between :want and :is as can be closed right now."
  [world]
  (let [now (:now world)
        want (:want world)
        ;; a failed component gets a fresh chance when its spec changes
        w0 (reduce (fn [w k]
                     (let [is (get-in w [:is k])]
                       (cond
                         (and (= :failed (:status is)) (contains? want k)
                              (not= (:hash is) (get-in want [k :hash])))
                         (assoc-in w [:is k] {:status :down :gen (:gen is) :restarts 0 :not-before 0})
                         (and (not (contains? want k)) (contains? #{:down :failed} (:status is)))
                         (update w :is dissoc k)
                         :else w)))
                   world
                   (keys (:is world)))
        late (overdue w0)
        w1 (:world late)
        gone (stale w1)
        ;; stop leaves first: only what nothing live still stands on
        stops (filterv (fn [k] (and (= :up (status w1 k)) (not (dependents-live? w1 k))))
                       (sort-by skey gone))
        w2 (reduce (fn [w k]
                     (update-in w [:is k] assoc :status :stopping
                                :deadline (+ now (or (get-in w [:is k :stop-ms]) STOP-MS))))
                   w1 stops)
        order (order-by-needs (reduce (fn [g k] (assoc g k (:needs (get want k)))) {} (keys want)))
        starts (filterv (fn [k]
                          (let [is (get-in w2 [:is k])]
                            (and (= :down (get is :status :down))
                                 (<= (or (:not-before is) 0) now)
                                 ;; nothing may still stand on the previous generation
                                 (not (dependents-live? w2 k))
                                 (every? (fn [n] (and (= :up (status w2 n)) (not (contains? gone n))))
                                         (:needs (get want k))))))
                        order)
        w3 (reduce (fn [w k]
                     (let [spec (get want k)
                           old (get-in w [:is k])]
                       (assoc-in w [:is k]
                                 {:status :starting
                                  :gen (inc (or (:gen old) 0))
                                  :hash (:hash spec)
                                  :needs (:needs spec)
                                  :deps (reduce (fn [m n] (assoc m n (get-in w [:is n :gen]))) {} (:needs spec))
                                  :restarts (or (:restarts old) 0)
                                  :not-before 0
                                  :stop-ms (or (:stop-ms spec) STOP-MS)
                                  :deadline (+ now (or (:start-ms spec) START-MS))})))
                   w2 starts)
        waits (keep (fn [k]
                      (let [is (get-in w3 [:is k])]
                        (cond
                          (and (= :down (:status is)) (contains? want k) (> (or (:not-before is) 0) now))
                          (:not-before is)
                          (contains? #{:starting :stopping} (:status is)) (:deadline is)
                          :else nil)))
                    (keys (:is w3)))
        actions (vec (concat
                      (:orphans world)
                      (:do late)
                      (map (fn [k] {:do :stop :key k :gen (get-in w3 [:is k :gen])}) stops)
                      (map (fn [k] {:do :start :key k :gen (get-in w3 [:is k :gen])
                                    :spec (get want k) :needs (:needs (get want k))})
                           starts)
                      (when (seq waits) [{:do :wake :at (apply min waits)}])))]
    {:world (dissoc w3 :orphans) :do actions}))

(defn backoff-ms [restarts]
  (min 30000 (* 250 (bit-shift-left 1 (min (max 0 restarts) 7)))))

(defn- fell
  "A component went down without being asked to."
  [world k error]
  (let [is (get-in world [:is k])
        now (:now world)
        ran (- now (or (:since is) now))
        n (if (and (:since is) (not (:lost is)) (> ran STABLE-MS)) 1 (inc (or (:restarts is) 0)))]
    (assoc-in world [:is k]
              (if (> n MAX-RESTARTS)
                {:status :failed :gen (:gen is) :hash (:hash is) :restarts n :error error}
                {:status :down :gen (:gen is) :restarts n :error error
                 :not-before (+ now (backoff-ms (dec n)))}))))

(defn- gone
  "The machine confirmed `k` is not running."
  [world k error]
  (let [is (get-in world [:is k])]
    (if (and (= :stopping (:status is)) (not (:lost is)))
      (assoc-in world [:is k] {:status :down :gen (:gen is) :restarts 0 :not-before 0})
      (fell world k (or error (when (:lost is) :lost))))))

(defn- census
  "Compare belief with a list of what is actually running ({k gen}). Nothing
   is assumed from a census, which may be old: whatever disagrees is ordered
   to stop, and the answer to that order settles it."
  [world running]
  (let [now (:now world)
        w1 (reduce (fn [w k]
                     (let [is (get-in w [:is k])]
                       (if (and (= :up (:status is)) (not= (:gen is) (get running k)))
                         (assoc-in w [:is k] (assoc is :status :stopping :lost true :deadline now))
                         w)))
                   world
                   (keys (:is world)))
        ;; running, but not a generation we are tracking: nobody owns it
        orphans (filterv (fn [k]
                           (let [is (get-in world [:is k])]
                             (not (and (contains? #{:up :starting :stopping} (:status is))
                                       (= (:gen is) (get running k))))))
                         (sort-by skey (keys running)))]
    (assoc w1 :orphans (mapv (fn [k] {:do :stop :key k :gen (get running k) :force true}) orphans))))

(defn absorb
  "Record what one event says happened, without deciding what to do next.
   Events are maps with :ev and :now:
     {:ev :want    :want m}          the desired state changed
     {:ev :started :key k :gen g}    a start finished (optional :info)
     {:ev :start-failed :key k :gen g :error e}
     {:ev :exited  :key k :gen g :error e}   it is gone, on its own or as ordered
     {:ev :stopped :key k :gen g}    a requested stop finished
     {:ev :census  :running {k gen}} what is actually running right now
     {:ev :tick}                     time passed
   Events about a generation that is no longer current are ignored, so late
   and reordered messages are harmless."
  [world event]
  (let [w0 (assoc world :now (or (:now event) (:now world) 0))
        k (:key event)
        is (get-in w0 [:is k])
        current? (and is (= (:gen event) (:gen is)))]
    (case (:ev event)
      :want (assoc w0 :want (:want event))
      :started (if (and current? (= :starting (:status is)))
                 (assoc-in w0 [:is k] (assoc (dissoc is :deadline) :status :up :since (:now w0) :info (:info event)))
                 w0)
      :start-failed (if (and current? (= :starting (:status is)))
                      (fell w0 k (:error event))
                      w0)
      :exited (if (and current? (contains? #{:up :starting :stopping} (:status is)))
                (gone w0 k (:error event))
                w0)
      :stopped (if (and current? (= :stopping (:status is)))
                 (gone w0 k nil)
                 w0)
      :census (census w0 (:running event))
      w0)))

(defn step
  "Apply one event to `world` and return {:world next :do [action ...]}.
   Actions: {:do :start :key k :gen g :spec s :needs [..]}, {:do :stop :key k :gen g}
   (with :force true when asked again), {:do :wake :at ms}.
   What the machine must honour: an order applies only to the generation it
   names; a stop for a generation that is not running is answered :stopped;
   and once told to stop generation g of a key it never starts g or older."
  [world event]
  (settle (absorb world event)))

(defn why
  "Why `k` is not up: the components at the root of the wait, each with its
   status and last error. Empty when `k` is up or has nothing in its way."
  [world k]
  (loop [todo [k] seen #{} roots []]
    (if (empty? todo)
      roots
      (let [c (first todo)
            more (subvec (vec todo) 1)]
        (if (contains? seen c)
          (recur more seen roots)
          (let [is (get-in world [:is c])
                st (get is :status :down)
                needs (get-in world [:want c :needs] [])
                waiting (filterv (fn [n] (not= :up (status world n))) needs)]
            (cond
              (= :up st) (recur more (conj seen c) roots)
              (seq waiting) (recur (into more waiting) (conj seen c) roots)
              :else (recur more (conj seen c)
                           (conj roots {:key c :status st :error (:error is)
                                        :retry-at (when (= :down st) (:not-before is))})))))))))

(defn settled?
  "True when nothing is in motion: every wanted component is up as wanted,
   has given up, or waits on one that has given up; nothing unwanted remains."
  [world]
  (and (every? (fn [k]
                 (let [is (get-in world [:is k])
                       st (get is :status :down)]
                   (or (= :failed st)
                       (and (= :up st) (= (:hash is) (get-in world [:want k :hash])))
                       (and (= :down st)
                            (let [roots (why world k)]
                              (and (seq roots) (every? (fn [r] (= :failed (:status r))) roots)))))))
               (keys (:want world)))
       (every? (fn [k] (contains? (:want world) k)) (keys (:is world)))
       (empty? (stale world))))

(defn plan
  "What `step` would do to move `world` to `want`, assuming every action
   succeeds at once. Returns the ordered actions; nothing is performed."
  [world want]
  (loop [r (step world {:ev :want :want want :now (:now world)})
         out []
         rounds 0]
    (let [acts (filterv (fn [a] (contains? #{:start :stop} (:do a))) (:do r))]
      (if (or (empty? acts) (> rounds 10000))
        (mapv (fn [a] (select-keys a [:do :key])) out)
        (let [w (reduce (fn [w a]
                          (absorb w {:ev (if (= :start (:do a)) :started :stopped)
                                     :key (:key a) :gen (:gen a) :now (:now w)}))
                        (:world r) acts)]
          (recur (settle w) (into out acts) (inc rounds)))))))
