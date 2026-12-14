;; Serialize one logical computation without moving its execution authority.
(ns data.single-flight (:require [data.bounded-cache :as cache] [runtime.activity :as activity]))

(def MAX-ACTIVE 2)
(defn- acquire-slot [nodes]
  (loop [i 0]
    (when (< i MAX-ACTIVE)
      (if (global/set_lock (tuple (tuple :data.shared-work.slot i) (ec.system.process/self)) nodes 0) i
        (recur (inc i))))))
(defn- await! [attempt until message]
  (or (attempt)
    (activity/waiting
      (fn []
        (loop []
          (when (>= (ec.core.time/monotonic-time :millisecond) until)
            (throw (ex-info message {:kind :shared-work-busy})))
          (Process/sleep 10)
          (or (attempt) (recur)))))))
(defn- with-slot [until f]
  ;; Nested compiler consumers retain the actual caller's native admission.
  (if (Process/get :data.single-flight/slot) (f)
    (let [nodes (list (ec.system/node))
          slot (await! #(acquire-slot nodes) until "Shared work capacity is busy")]
      (try (Process/put :data.single-flight/slot slot) (f)
        (finally (Process/delete :data.single-flight/slot)
          (global/del_lock (tuple (tuple :data.shared-work.slot slot) (ec.system.process/self)) nodes))))))

(defn with-key
  "Run f in its actual caller under one VM-local key. Waiters recheck their
   cache after admission. A dead holder releases native admission; no result
   message can release it early. Waiting is bounded and never starts duplicate
   work. Keys must have finite data identities; recursive acquisition refuses."
  ([key f] (with-key key 30000 f))
  ([key wait-ms f]
   (when-not (and (int? wait-ms) (<= 0 wait-ms 60000))
     (throw (ex-info "Invalid shared work wait" {:kind :invalid-shared-work-wait})))
   (let [normalized (cache/key-data [(BeamLisp.Env/env_id) key] 0)
         charge (when normalized (cache/footprint normalized))]
     (when-not (and charge (<= charge 1048576))
       (throw (ex-info "Shared work requires a finite key" {:kind :invalid-shared-work-key})))
     (let [id (tuple :data.shared-work (crypto/hash :sha256 (ec.data.bytes/term-encode normalized)))
           held (Process/get :data.single-flight/held #{})
           lock (tuple id (ec.system.process/self)) nodes (list (ec.system/node))
           until (+ wait-ms (ec.core.time/monotonic-time :millisecond))]
       (when (contains? held id)
         (throw (ex-info "Recursive shared work cannot await itself" {:kind :recursive-shared-work})))
       (await! #(global/set_lock lock nodes 0) until "Shared work admission is busy")
       (try
         (Process/put :data.single-flight/held (conj held id))
         (with-slot until f)
         (finally (Process/put :data.single-flight/held held) (global/del_lock lock nodes)))))))

(defn value [name key revision f]
  (if (nil? revision) (do (activity/mark! :computed) (f))
    (do (cache/ready! name)
      ;; A retained answer is not a job. It remains readable even when every
      ;; computation slot is occupied; both paths use the same function stamp.
      (let [stamp (cache/computation-revision revision f)
            hit (when stamp (cache/lookup name key stamp))]
        (if (:hit? hit) (do (activity/mark! :reused) (:value hit))
          (with-key [name key revision]
            (fn []
              ;; Keep the original function stamp; wrapping f changes its identity.
              (let [hit (when stamp (cache/lookup name key stamp))]
                (if (:hit? hit) (do (activity/mark! :reused) (:value hit))
                  (do (activity/mark! :computed)
                    (let [v (f)]
                      (when (and stamp (not (cache/put! name key stamp v))) (activity/mark! :declined))
                      v)))))))))))
