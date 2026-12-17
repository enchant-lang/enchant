(ns ^:native rig.mesh.sim
  "Deterministic Simulation Testing (DST) for distributed Datom meshes.

   Drives real `datom.replica.concurrent`, `datom.lease`, and `rig.mesh.process`
   connections over `ec.system.concurrent.simulation/run-world` under seeded:
     - Network partitions (symmetric / asymmetric)
     - Message drops, duplicates, and out-of-order jitter
     - Lease handoffs, expiry advances, and stale-owner write attempts
     - Duplicate durable process command retries and outbox dispatches

   Every failing invariant shrinks to a single reproducible integer seed."
  (:require [datom :as d]
            [datom.lease :as lease]
            [datom.replica.concurrent :as concurrent]
            [datom.store.durable :as disk]
            [ec.system.concurrent.simulation :as sim]
            [rig.mesh.process :as proc]))

(defn- mesh-schema []
  (let [base (into (into (vec lease/schema) concurrent/schema) proc/schema)
        seen (atom #{})]
    (reduce (fn [acc attr]
              (if (contains? @seen (:db/ident attr))
                acc
                (do (swap! seen conj (:db/ident attr)) (conj acc attr))))
            []
            base)))

(defn- partitioned? [partitions now from to]
  (some (fn [{:keys [a b start end]}]
          (and (<= start now) (< now end)
               (or (and (= from a) (= to b))
                   (and (= from b) (= to a)))))
        partitions))

(defn- make-node-state [sim-dir node-id]
  (let [ndir (str sim-dir "/" (name node-id))]
    (ec.io.files/mkdir-p ndir)
    {:id node-id
     :dir ndir
     :conn (d/connect-with (disk/open ndir {:layout :paged-ranges}) (mesh-schema))
     :acked-edits []
     :fenced-commits []
     :stale-rejections 0
     :outbox-log []
     :violations []}))

(defn- close-nodes! [states sim-dir]
  (doseq [[_ st] states]
    (when (:conn st)
      (try (d/close! (:conn st)) (catch _ nil))))
  (when (and sim-dir (ec.io.files/exists? sim-dir))
    (try (ec.io.files/rm-rf sim-dir) (catch _ nil))))

(defn- known-edit? [conn edit-id]
  (boolean (first (d/eids-by (d/db conn) :concurrent/hash edit-id))))

(defn- handle-sim-event [opts actor-id st msg ctx]
  (let [conn (:conn st)
        now (:now ctx)
        kind (:ev msg)
        partitions (or (:partitions opts) [])
        dup-mod (or (:dup-mod opts) 0)
        reg-key (or (:reg-key opts) "shared-register")]
    (case kind
      :put-register
      (let [val (:value msg)
            nonce (str (name actor-id) "-" (:step ctx) "-" (:seq msg))
            snap (concurrent/snapshot! conn reg-key)
            ev (concurrent/edit snap nonce val)
            _ (concurrent/accept! conn reg-key ev)
            peers (remove #{actor-id} (:nodes opts))
            emits (vec
                    (mapcat
                      (fn [peer]
                        (if (partitioned? partitions now actor-id peer)
                          []
                          (let [base {:to peer :delay 1 :msg {:ev :deliver-edit :from actor-id :edit ev}}
                                roll (sim/rng-next (+ (* 3571 (:seed ctx)) (* 17 (:step ctx))))
                                dup? (and (> dup-mod 0) (= 0 (rem roll dup-mod)))]
                            (if dup? [base (assoc base :delay 3)] [base]))))
                      peers))]
        {:state (update st :acked-edits conj (:id ev))
         :emit emits})

      :deliver-edit
      (let [from (:from msg)
            ev (:edit msg)]
        (if (partitioned? partitions now from actor-id)
          {:state st :emit []}
          (let [known (known-edit? conn (:id ev))]
            (if known
              {:state st :emit []}
              (let [parents-ok? (every? #(known-edit? conn %) (:parents ev))]
                (if parents-ok?
                  (do (concurrent/accept! conn reg-key ev)
                      {:state st :emit []})
                  ;; Parent missing due to reorder/partition — request sync round later
                  {:state st
                   :emit [{:to from :delay 2 :msg {:ev :sync-request :from actor-id}}]}))))))

      :sync-request
      (let [requester (:from msg)]
        (if (partitioned? partitions now actor-id requester)
          {:state st :emit []}
          (let [f (concurrent/fetcher! conn reg-key)]
            {:state st
             :emit [{:to requester :delay 1 :msg {:ev :sync-reply :from actor-id :fetcher f}}]})))

      :sync-reply
      (let [from (:from msg)]
        (if (partitioned? partitions now from actor-id)
          {:state st :emit []}
          (do (concurrent/pull! conn reg-key (:fetcher msg))
              {:state st :emit []})))

      :acquire-lease
      (let [tok (lease/acquire! conn (:resource msg) (:owner msg) (:ttl-ms msg) {:now now})]
        {:state (assoc st :last-token tok)
         :emit []})

      :handoff-lease
      (let [tok (:last-token st)
            tok2 (lease/handoff! conn tok (:new-owner msg) (:ttl-ms msg) {:now now})]
        {:state (assoc st :stale-token tok :last-token tok2)
         :emit []})

      :try-fenced-write
      (let [tok (if (:use-stale? msg) (:stale-token st) (:last-token st))
            cmd-id (:cmd-id msg)
            proc-id (or (:proc-id msg) "order-proc")
            decide (fn [prior payload _ctx]
                     (let [n (inc (or (:count (:state prior)) 0))]
                       {:state {:count n :last (:v payload)}
                        :result {:accepted n}
                        :obligations [{:id (str cmd-id "/ob") :kind :notify :payload payload}]}))]
        (if (nil? tok)
          {:state st :emit []}
          (try
            (let [r (proc/step! conn proc-id cmd-id (:payload msg) decide {:lease tok :now now})
                  prev-max (if (seq (:fenced-commits st))
                             (apply max (map :epoch (:fenced-commits st)))
                             0)
                  mono-ok? (or (:replayed? r) (>= (:epoch tok) prev-max))
                  bad (cond-> []
                        (:use-stale? msg)
                        (conj {:violation :stale-token-accepted :token tok :at now})
                        (not mono-ok?)
                        (conj {:violation :non-monotonic-fence :token tok :prev-max prev-max :at now}))]
              {:state (-> st
                          (update :fenced-commits conj {:epoch (:epoch tok) :owner (:owner tok)
                                                        :cmd-id cmd-id :replayed? (:replayed? r)})
                          (update :violations into bad))
               :emit []})
            (catch e
              (let [d (or (ex-data e) {})]
                (if (:use-stale? msg)
                  {:state (update st :stale-rejections inc) :emit []}
                  {:state (update st :violations conj
                                  {:violation :unexpected-fenced-failure
                                   :error (ex-message e) :data d :at now})
                   :emit []}))))))

      :dispatch-outbox
      (let [exec-log (atom [])
            _ (proc/dispatch-pending! conn (name actor-id)
                                      (fn [ob]
                                        (swap! exec-log conj (:id ob))
                                        {:status :done :result {:sent (:id ob)}})
                                      {:now now})]
        {:state (update st :outbox-log into @exec-log)
         :emit []})

      {:state st :emit []})))

(defn run-seed
  "Run one deterministic mesh simulation for integer `seed`.
   Options:
     :nodes       vector of node keywords (default [:east :west :north])
     :edits       number of concurrent register writes (default 12)
     :drop-mod    message drop modulus (default 5; 0 = lossless)
     :dup-mod     duplicate delivery modulus (default 4; 0 = no dups)
     :max-jitter  max virtual tick jitter (default 6)
     :partitions  vector of `{:a k1 :b k2 :start t1 :end t2}`
     :max-steps   safety cap (default 4000)"
  ([seed] (run-seed seed {}))
  ([seed opts]
   (let [nodes (or (:nodes opts) [:east :west :north])
         n-nodes (count nodes)
         n-edits (or (:edits opts) 12)
         reg-key (or (:reg-key opts) "desk-policy")
         partitions (or (:partitions opts)
                        [{:a (nth nodes 0) :b (nth nodes 1) :start 15 :end 95}
                         {:a (nth nodes 1) :b (nth nodes 2) :start 40 :end 110}])
         sim-opts (assoc opts :nodes nodes :reg-key reg-key :partitions partitions
                         :dup-mod (if (contains? opts :dup-mod) (:dup-mod opts) 4))
         sim-dir (str (ec.sys/tmp-dir) "/ec-mesh-sim-" seed "-" (ec.sys/unique-id))
         _ (ec.io.files/mkdir-p sim-dir)
         init-states (reduce (fn [m k] (assoc m k (make-node-state sim-dir k))) {} nodes)
         ;; Seeded concurrent register writes across partitioned nodes
         edit-events (loop [i 0 rng (sim/rng-next (+ seed 101)) out []]
                       (if (>= i n-edits)
                         out
                         (let [r1 (sim/rng-next rng)
                               r2 (sim/rng-next r1)
                               target (nth nodes (rem r1 n-nodes))
                               at (+ 5 (rem r2 120))]
                           (recur (inc i) r2
                                  (conj out {:at at :to target
                                             :msg {:ev :put-register
                                                   :seq i
                                                   :value (str "v-" i "-" (name target))}})))))
         ;; Fenced lease + durable process retries + handoff + stale-writer attacks on primary
         primary (first nodes)
         lease-events [{:at 10 :to primary :msg {:ev :acquire-lease :resource "orders" :owner "east-1" :ttl-ms 500}}
                       {:at 20 :to primary :msg {:ev :try-fenced-write :cmd-id "cmd-1" :payload {:v 1}}}
                       ;; Duplicate retry of cmd-1 (must replay cleanly without duplicating outbox)
                       {:at 25 :to primary :msg {:ev :try-fenced-write :cmd-id "cmd-1" :payload {:v 1}}}
                       {:at 30 :to primary :msg {:ev :dispatch-outbox}}
                       ;; Handoff to east-2 (bumps epoch to 2)
                       {:at 40 :to primary :msg {:ev :handoff-lease :resource "orders" :new-owner "east-2" :ttl-ms 500}}
                       ;; Stale east-1 tries to write (MUST be rejected!)
                       {:at 50 :to primary :msg {:ev :try-fenced-write :use-stale? true :cmd-id "cmd-stale-1" :payload {:v 999}}}
                       ;; Valid east-2 writes cmd-2 + duplicate retry + dispatch
                       {:at 60 :to primary :msg {:ev :try-fenced-write :cmd-id "cmd-2" :payload {:v 2}}}
                       {:at 65 :to primary :msg {:ev :try-fenced-write :cmd-id "cmd-2" :payload {:v 2}}}
                       {:at 70 :to primary :msg {:ev :try-fenced-write :use-stale? true :cmd-id "cmd-stale-2" :payload {:v 888}}}
                       {:at 80 :to primary :msg {:ev :dispatch-outbox}}
                       ;; Repeated dispatch must execute 0 extra times
                       {:at 90 :to primary :msg {:ev :dispatch-outbox}}]
         ;; Post-partition anti-entropy healing rounds
         heal-events (vec (for [t [130 160 190 220]
                                a nodes
                                b nodes
                                :when (not= a b)]
                            {:at t :to a :msg {:ev :sync-request :from b}}))
         all-events (into (into edit-events lease-events) heal-events)]
     (try
       (let [w (sim/run-world seed init-states all-events
                              (fn [id st msg ctx] (handle-sim-event sim-opts id st msg ctx))
                              {:max-steps (or (:max-steps opts) 4000)
                               :max-jitter (or (:max-jitter opts) 6)
                               :drop-mod (if (contains? opts :drop-mod) (:drop-mod opts) 5)})
             final-states (:states w)
             ;; Check convergence & zero lost acknowledged edits
             all-acked (set (mapcat :acked-edits (vals final-states)))
             snaps (reduce (fn [m k]
                             (assoc m k (concurrent/snapshot! (:conn (get final-states k)) reg-key)))
                           {} nodes)
             first-snap (get snaps (first nodes))
             converged? (every? (fn [k]
                                  (let [s (get snaps k)]
                                    (and (= (:heads s) (:heads first-snap))
                                         (= (:values s) (:values first-snap)))))
                                nodes)
             lost-edits (count (filter (fn [eid]
                                         (not (every? #(known-edit? (:conn (get final-states %)) eid)
                                                      nodes)))
                                       all-acked))
             p-st (get final-states primary)
             outbox-log (:outbox-log p-st)
             dup-effects (- (count outbox-log) (count (set outbox-log)))
             violations (vec (mapcat :violations (vals final-states)))
             extra-v (cond-> violations
                       (not converged?) (conj {:violation :divergent-replicas :snaps snaps})
                       (pos? lost-edits) (conj {:violation :lost-acknowledged-edits :lost lost-edits})
                       (pos? dup-effects) (conj {:violation :duplicate-outbox-effects :log outbox-log})
                       (not= 2 (:stale-rejections p-st)) (conj {:violation :missing-stale-rejection
                                                                :observed (:stale-rejections p-st)}))]
         {:ok? (empty? extra-v)
          :seed seed
          :steps (:steps w)
          :acknowledged-edits (count all-acked)
          :lost-edits lost-edits
          :converged? converged?
          :fenced-commits (count (:fenced-commits p-st))
          :stale-rejections (:stale-rejections p-st)
          :outbox-executions (count outbox-log)
          :duplicate-effects dup-effects
          :violations extra-v})
       (finally
         (close-nodes! init-states sim-dir))))))

(defn fuzz
  "Run `run-seed` across seeds `1..n`. Returns summary with aggregate counters or
   the first failing seed."
  ([n] (fuzz n {}))
  ([n opts]
   (loop [s 1 total-steps 0 total-edits 0 total-stale 0 total-outbox 0]
     (if (> s n)
       {:ok? true
        :passed n
        :total-steps total-steps
        :total-acknowledged-edits total-edits
        :total-stale-rejections total-stale
        :total-outbox-executions total-outbox
        :lost-edits 0
        :duplicate-effects 0}
       (let [r (run-seed s opts)]
         (if (:ok? r)
           (recur (inc s)
                  (+ total-steps (:steps r))
                  (+ total-edits (:acknowledged-edits r))
                  (+ total-stale (:stale-rejections r))
                  (+ total-outbox (:outbox-executions r)))
           {:ok? false :failing-seed s :report r}))))))
