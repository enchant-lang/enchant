(ns datom.parallel-repair-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.audit :as audit] [datom.replica.attributes :as a] [datom.replica.repair :as r]))

(def p (a/causal-plan "inbox" {:hours :counter}))
(def root (store/fresh-path ".pool"))
(defn open [suffix] (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) r/schema))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn wait-for [ready?]
  (loop [left 2000]
    (cond (ready?) true
          (zero? left) false
          :else (do (ec.system.process/sleep 2) (recur (dec left))))))

(let [source (open "source") target (open "target")
      peers [["slow" 1] ["lost" 1] ["fast" 1] ["mirror" 1]]
      directory (atom peers) endpoints (atom {})
      lookup (fn [name epoch] (get @endpoints [name epoch]))
      make (fn [width] (r/parallel-service target p (fn [] @directory) lookup 2 4096 width))
      tick (make 2)
      calls (atom []) active (atom 0) peak (atom 0)
      started (atom false) release (atom false)
      wrap (fn [name]
             (let [serve (r/serve source p name 1)]
               (fn [request]
                 (swap! calls conj name)
                 (swap! peak max (swap! active inc))
                 (try
                   (case name
                     "slow" (do (reset! started true)
                               (assert (wait-for #(deref release))))
                     "lost" (do (assert (wait-for #(deref started)))
                               (throw (ex-info "Unavailable" {:kind :offline})))
                     nil)
                   (serve request)
                   (finally (swap! active dec))))))]
  (try
    (doseq [width [0 9 1.5]] (assert (= :invalid-concurrency (refused #(make width)))))
    (doseq [bad [[["x" 1] ["x" 1]] [["x" 1 2]] [[nil 1]] [["x" 0]]]]
      (reset! directory bad)
      (assert (= :invalid-membership (refused #(tick 0)))))
    (reset! directory [])
    (assert (= [] (tick 0)))
    (reset! directory peers)
    (reset! endpoints (zipmap peers (mapv #(wrap (first %)) peers)))
    (let [edit (a/prepare (d/db source) p "one" [["ticket" :hours :add 3]])]
      (a/accept! source p edit)
      ;; While slow is still blocked, a single remaining lane must work
      ;; through an error and commit the two healthy peers' cursors.
      (let [job (Task/async (fn [] (tick 0)))
            caught? (fn []
                      (let [db (d/db target)]
                        (every? (fn [name]
                                  (= 1 (:sync/through (d/entity db [:sync/source (r/endpoint p name 1)]))))
                                ["fast" "mirror"])))
            during (try
                     [(wait-for #(deref started)) (refused #(tick 1)) (wait-for caught?)]
                     (finally (reset! release true)))
            rows (Task/await job 20000)]
        (assert (= [true :repair-in-progress true] during))
        (assert (= 2 @peak))
        (assert (zero? @active))
        (assert (= ["fast" "lost" "mirror" "slow"] (vec (sort @calls))))
        (assert (= peers (mapv :peer rows)))
        (assert (= [:ok :retry :ok :ok] (mapv :status rows)))
        (assert (= :offline (:reason (second rows))))
        (assert (every? #(not (contains? % :changes)) rows))
        (assert (not (:caught-up (r/progress nil rows))))
        (assert (= :waiting (:status (second (tick 1))))))
      (swap! endpoints assoc ["lost" 1] (r/serve source p "lost" 1))
      (assert (:caught-up (r/progress nil (tick 100))))
      (assert (= 3 (:value (a/inspect (d/db target) p "ticket" :hours))))
      (assert (= 1 (count (:batches (a/changes! target p nil 4 4096)))))
      ;; Kill a worker during transport. No cursor for this generation
      ;; may be assumed and no missing worker may strand the caller.
      (reset! directory [["new" 1]])
      (swap! endpoints assoc ["new" 1] (fn [_]
                                         (ec.system.process/exit (ec.system.process/self) :kill)
                                         (ec.system.process/sleep 100)))
      (let [rows (tick 200)]
        (assert (= :worker-lost (:reason (first rows))))
        (assert (not (:caught-up (r/progress nil rows)))))
      (swap! endpoints assoc ["new" 1] (r/serve source p "new" 1))
      (assert (= :waiting (:status (first (tick 201)))))
      (assert (:caught-up (r/progress nil (tick 300))))
      (assert (= 1 (:high (a/head (d/db target) p))))
      (assert (receive [:DOWN _ :process _ _] false (after 0 true))))
    (finally
      (d/close! target) (d/close! source)
      (doseq [name ["source" "target"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))

;; Two histories share a root, then independently add to the same cell.
;; Compare signed replay at every local position with full recomputation.
(let [left (open "left") right (open "right") dst (open "merge")
      base (a/prepare (d/db left) p "base" [["ticket" :hours :add 1]])
      peers [["left" 1] ["right" 1]]
      servers (zipmap peers [(r/serve left p "left" 1) (r/serve right p "right" 1)])
      tick (r/parallel-service dst p (fn [] peers) (fn [name epoch] (get servers [name epoch])) 2 4096 2)]
  (try
    (doseq [[c nonce n] [[left "l" 2] [right "r" 4]]]
      (a/accept! c p base)
      (a/accept! c p (a/prepare (d/db c) p nonce [["ticket" :hours :add n]] (:id base))))
    (assert (:caught-up (r/progress nil (tick 0))))
    (let [db (d/db dst) page (a/changes! dst p nil 8 16384)
          apply-row (fn [rows [sign cell v]]
                      (let [row (conj cell v)]
                        (assert (= (= -1 sign) (contains? rows row)))
                        (if (= 1 sign) (conj rows row) (disj rows row))))]
      (assert (= 3 (count (:batches page))))
      (assert (= (:id base) (:id (first (:batches page)))))
      (reduce (fn [[events rows] batch]
                (let [prefix (conj events (a/event db (:id batch)))
                      next (reduce apply-row rows (:delta batch))]
                  (assert (= next (:rows (audit/project p prefix))))
                  [prefix next]))
              [[] #{}] (:batches page))
      (assert (= #{["ticket" :hours 7]} (:rows (audit/compare-cut db p))))
      (assert (:caught-up (r/progress nil (tick 1))))
      (assert (empty? (:batches (a/changes! dst p (:through page) 8 16384)))))
    (finally
      (doseq [c [left right dst]] (d/close! c))
      (doseq [name ["left" "right" "merge"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))
