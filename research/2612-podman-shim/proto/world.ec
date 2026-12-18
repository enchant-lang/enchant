(ns proto.world
  "Bitemporal Datom Mirror, O(Δ) Speculative Forward Blast Radius (`datom.world/overlay`),
   Incremental DBSP Network & Dependency Reachability (`datom.change.dbsp.reach`),
   Multiverse Algebraic Time-Travel (`datom.db.multiverse`), and 4-Axis Moldable
   Inspection (`clojure.datafy`) over a live Podman runtime."
  (:require [clojure.datafy :as datafy]
            [clojure.string :as str]
            [datom :as d]
            [datom.change.dbsp.reach :as reach]
            [datom.db.multiverse :as mv]
            [datom.world :as dworld]
            [proto.shim :as shim]))

(defn now-us [] (ec.core.time/monotonic-time :microsecond))

;; ---------------------------------------------------------------------------
;; 1. Datom Schema for Reified Podman Worlds
;; ---------------------------------------------------------------------------

(def podman-schema
  [{:db/ident :ctr/name        :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :ctr/id          :db/valueType :db.type/string}
   {:db/ident :ctr/image       :db/valueType :db.type/string}
   {:db/ident :ctr/status      :db/valueType :db.type/keyword :db/index true}
   {:db/ident :ctr/memory      :db/valueType :db.type/long}
   {:db/ident :ctr/privileged? :db/valueType :db.type/boolean}
   {:db/ident :ctr/host-port   :db/valueType :db.type/long    :db/cardinality :db.cardinality/many}
   {:db/ident :ctr/network     :db/valueType :db.type/string  :db/cardinality :db.cardinality/many}
   {:db/ident :ctr/depends-on  :db/valueType :db.type/string  :db/cardinality :db.cardinality/many}
   {:db/ident :ctr/mount-src   :db/valueType :db.type/string  :db/cardinality :db.cardinality/many}
   {:db/ident :ctr/env-edn     :db/valueType :db.type/term}
   {:db/ident :ctr/spec        :db/valueType :db.type/term}
   {:db/ident :net/name        :db/valueType :db.type/string  :db/unique :db.unique/identity}
   {:db/ident :net/internal?   :db/valueType :db.type/boolean}
   {:db/ident :vol/name        :db/valueType :db.type/string  :db/unique :db.unique/identity}])

(def mv-schema
  [:image :status :memory :port :env-hash])

(defn make-podman-world
  "Create a living Enchant Podman world backed by:
     - a bitemporal Datom connection (`conn`)
     - a zero-copy `datom.db.multiverse` columnar mirror (`mv`)
     - an incremental `datom.change.dbsp.reach` reachability index (`dbsp-reach`)
     - host resource limits (`limits`, e.g. {:memory (* 2 1024 1024 1024)})"
  ([] (make-podman-world {}))
  ([{:keys [limits] :or {limits {:memory (* 2 1024 1024 1024)}}}]
   (let [conn (d/connect podman-schema)
         _ (d/transact! conn [{:db/id -1 :net/name "podman" :net/internal? false}])
         mv-world (mv/create-world [] mv-schema :id)]
     {:conn conn
      :mv mv-world
      :limits limits
      :reach (atom nil)
      :reach-basis (atom 0)
      :tx-log (atom [])})))

;; ---------------------------------------------------------------------------
;; 2. Mirroring Podman Lifecycle Events into Datom + Multiverse + DBSP Reach
;; ---------------------------------------------------------------------------

(defn- env-digest [env-map]
  (subs (ec.io.crypto/hex-encode (ec.io.crypto/sha256 (pr-str (sort-by first (or env-map {}))))) 0 12))

(defn- update-reach! [pw added-edges removed-edges]
  (let [prev-st @(:reach pw)
        prev-b (if prev-st (:basis prev-st) nil)
        next-b (swap! (:reach-basis pw) inc)
        view {:query :podman/deps
              :previous prev-b
              :basis next-b
              :added (set added-edges)
              :removed (set removed-edges)}
        next-st (reach/advance prev-st view)]
    (reset! (:reach pw) next-st)
    next-st))

(defn mirror-after-exec!
  "Hook for `shim/make-shim`: after Podman succeeds, commit the observed state
   into Datom, Multiverse, and the incremental DBSP reachability graph."
  [pw ast res]
  (when (= 0 (:exit res))
    (let [conn (:conn pw)
          cmd (:cmd ast)]
      (case cmd
        ("run" "create")
        (when-let [c (:container res)]
          (let [ports (vec (keep :host (:ports c)))
                nets (vec (or (:networks c) ["podman"]))
                deps (vec (or (:depends-on c) []))
                mounts (vec (map :source (:mounts c)))
                ent (cond-> {:db/id -1
                             :ctr/name (:name c)
                             :ctr/id (:short-id c)
                             :ctr/image (:image c)
                             :ctr/status (:status c)
                             :ctr/memory (or (:memory c) 0)
                             :ctr/privileged? (boolean (:privileged? c))
                             :ctr/env-edn (or (:env c) {})
                             :ctr/spec c}
                      (seq ports) (assoc :ctr/host-port ports)
                      (seq nets) (assoc :ctr/network nets)
                      (seq deps) (assoc :ctr/depends-on deps)
                      (seq mounts) (assoc :ctr/mount-src mounts))
                rep (d/transact! conn [ent])
                tx (:tx rep)
                _ (mv/transact! (:mv pw)
                                [[(:name c) :image (:image c) true]
                                 [(:name c) :status (:status c) true]
                                 [(:name c) :memory (or (:memory c) 0) true]
                                 [(:name c) :port (or (first ports) 0) true]
                                 [(:name c) :env-hash (env-digest (:env c)) true]])
                dep-edges (mapv (fn [d] [(:name c) d]) deps)]
            (when (seq dep-edges) (update-reach! pw dep-edges []))
            (swap! (:tx-log pw) conj {:tx tx :mv-tx (mv/current-tx (:mv pw))
                                      :op (keyword cmd) :target (:name c)})))

        ("stop" "start")
        (let [target (first (:positional ast))
              new-st (if (= cmd "stop") :exited :running)
              db (d/db conn)
              ent (d/entity db [:ctr/name target])]
          (when ent
            (let [rep (d/transact! conn [[:db/add (:db/id ent) :ctr/status new-st]])]
              (mv/transact! (:mv pw) [[target :status new-st true]])
              (swap! (:tx-log pw) conj {:tx (:tx rep) :mv-tx (mv/current-tx (:mv pw))
                                        :op (keyword cmd) :target target}))))

        "rm"
        (let [target (first (:positional ast))
              db (d/db conn)
              ent (d/entity db [:ctr/name target])]
          (when ent
            (let [pulled (d/pull db '[*] (:db/id ent))
                  old-deps (mapv (fn [d] [target d]) (or (:ctr/depends-on pulled) []))
                  rep (d/transact! conn [[:db/retractEntity (:db/id ent)]])]
              (mv/transact! (:mv pw) [[target :status nil false]])
              (when (seq old-deps) (update-reach! pw [] old-deps))
              (swap! (:tx-log pw) conj {:tx (:tx rep) :mv-tx (mv/current-tx (:mv pw))
                                        :op :rm :target target}))))

        "network"
        (when (= "create" (:subcmd ast))
          (let [nm (second (:positional ast))]
            (d/transact! conn [{:db/id -1 :net/name nm :net/internal? (boolean (get-in ast [:flags "--internal"]))}])))

        "volume"
        (when (= "create" (:subcmd ast))
          (let [nm (second (:positional ast))]
            (d/transact! conn [{:db/id -1 :vol/name nm}])))

        nil))))

;; ---------------------------------------------------------------------------
;; 3. Speculative Forward Blast Radius (`datom.world/overlay`)
;; ---------------------------------------------------------------------------

(defn speculate-run
  "Before touching Podman, overlay the proposed `podman run` spec into a zero-side-effect
   `datom.world/overlay` copy-on-write Datom sandbox and detect:
     - port clashes with running containers
     - total host memory budget overruns
     - missing networks
     - dangerous host mounts (/var/run/docker.sock, podman.sock, /)"
  [pw run-argv]
  (let [t0 (now-us)
        ast (shim/parse-podman-argv run-argv)
        spec (:spec ast)
        base-db (d/db (:conn pw))
        cname (or (:name spec) "speculative_ctr")
        ports (vec (keep :host (:ports spec)))
        nets (if (seq (:networks spec)) (vec (:networks spec)) ["podman"])
        mounts (vec (map :source (:mounts spec)))
        tx-op (cond-> {:db/id -1
                       :ctr/name cname
                       :ctr/image (or (:image spec) "")
                       :ctr/status :running
                       :ctr/memory (or (:memory spec) 0)
                       :ctr/privileged? (boolean (:privileged? spec))}
                (seq ports) (assoc :ctr/host-port ports)
                (seq nets) (assoc :ctr/network nets)
                (seq mounts) (assoc :ctr/mount-src mounts))
        rep (d/with (:conn pw) [tx-op])
        sb-db (:db-after rep)
        ;; Query 1: Port clashes between running containers in the speculative world!
        port-clashes (vec (for [[p na nb] (d/q '[:find ?p ?na ?nb
                                                 :where [?a :ctr/status :running]
                                                        [?b :ctr/status :running]
                                                        [?a :ctr/host-port ?p]
                                                        [?b :ctr/host-port ?p]
                                                        [?a :ctr/name ?na]
                                                        [?b :ctr/name ?nb]
                                                        [(< ?a ?b)]]
                                               sb-db)]
                            {:problem :port-clash :port p :containers [na nb]}))
        ;; Query 2: Host memory budget check across all running containers!
        total-mem (or (ffirst (d/q '[:find (sum ?m) :with ?e
                                     :where [?e :ctr/status :running]
                                            [?e :ctr/memory ?m]]
                                   sb-db))
                      0)
        mem-limit (get-in pw [:limits :memory])
        mem-over (when (and mem-limit (> total-mem mem-limit))
                   [{:problem :memory-over :projected-bytes total-mem :limit-bytes mem-limit}])
        ;; Query 3: Missing networks!
        known-nets (set (map first (d/q '[:find ?n :where [?e :net/name ?n]] sb-db)))
        missing-nets (vec (for [n nets :when (not (contains? known-nets n))]
                            {:problem :missing-network :network n}))
        ;; Query 4: Dangerous privilege / host socket lint!
        sec-flags (vec (concat
                        (when (:privileged? spec)
                          [{:problem :privileged-container :severity :high}])
                        (for [m (:mounts spec)
                              :when (or (= "/" (:source m))
                                        (str/includes? (:source m) "podman.sock")
                                        (str/includes? (:source m) "docker.sock"))]
                          {:problem :dangerous-host-mount :source (:source m) :severity :critical})))
        problems (vec (concat port-clashes mem-over missing-nets sec-flags))
        t1 (now-us)]
    {:safe? (empty? problems)
     :problems problems
     :projected-memory-bytes total-mem
     :overlay-basis (d/basis-t sb-db)
     :base-basis (d/basis-t base-db)
     :latency-us (- t1 t0)}))

(defn blast-radius-of
  "Compute the exact transitive downstream blast radius if `target-name` is stopped
   or removed, using the incremental DBSP reachability state + Datom metadata."
  [pw target-name]
  (let [db (d/db (:conn pw))
        rst @(:reach pw)
        ;; Every container `c` where `[c target-name]` is in transitive reachability!
        dependents (vec (sort (keep (fn [[from to]]
                                      (when (= to target-name) from))
                                    (:rows rst))))
        affected-ports (vec (sort (mapcat (fn [nm]
                                            (when-let [e (d/entity db [:ctr/name nm])]
                                              (or (:ctr/host-port (d/pull db '[:ctr/host-port] (:db/id e))) [])))
                                          (cons target-name dependents))))]
    {:target target-name
     :direct-and-transitive-dependents dependents
     :affected-count (count dependents)
     :exposed-ports-impacted affected-ports}))

;; ---------------------------------------------------------------------------
;; 4. Scale Benchmark: O(Δ) DBSP Incremental Reachability Over 60 Microservices
;; ---------------------------------------------------------------------------

(defn benchmark-dbsp-topology
  "Build a 60-container multi-tier microservice fleet (10 independent shards of 6
   services each) in `datom.change.dbsp.reach`, then mutate ONE single link in shard 0
   and verify that DBSP visits ONLY the tiny affected ancestor subgraph instead of
   recomputing all 60 services!"
  []
  (let [;; 10 shards: s{k}-ingress -> s{k}-api -> s{k}-worker -> s{k}-cache -> s{k}-db -> s{k}-storage
        init-edges (vec (for [s (range 10)
                              [a b] [["ingress" "api"]
                                     ["api" "worker"]
                                     ["worker" "cache"]
                                     ["cache" "db"]
                                     ["db" "storage"]]]
                          [(str "s" s "-" a) (str "s" s "-" b)]))
        st0 (reach/advance nil {:query :fleet/topo :previous nil :basis 1
                                :added (set init-edges) :removed #{}})
        ;; Now simulate a developer accidentally bridging s0-api directly to s9-db (cross-shard leak!)
        t0 (now-us)
        st1 (reach/advance st0 {:query :fleet/topo :previous 1 :basis 2
                                :added #{["s0-api" "s9-db"]} :removed #{}})
        t1 (now-us)
        leaked-to-s9-db? (contains? (:rows st1) ["s0-ingress" "s9-db"])
        ;; Now remove the accidental bridge and verify O(Δ) retraction!
        t2 (now-us)
        st2 (reach/advance st1 {:query :fleet/topo :previous 2 :basis 3
                                :added #{} :removed #{["s0-api" "s9-db"]}})
        t3 (now-us)]
    {:total-containers 60
     :initial-paths (count (:rows st0))
     :add-visited-nodes (:visited st1)
     :add-latency-us (- t1 t0)
     :cross-shard-leak-detected? leaked-to-s9-db?
     :added-paths-on-bridge (count (:added st1))
     :retract-visited-nodes (:visited st2)
     :retract-latency-us (- t3 t2)
     :leak-cleared-after-retract? (not (contains? (:rows st2) ["s0-ingress" "s9-db"]))}))

;; ---------------------------------------------------------------------------
;; 5. Bitemporal Time-Travel & Algebraic `git blame` for Containers
;; ---------------------------------------------------------------------------

(defn snapshot-as-of
  "Query the exact container fleet as of historical Datom transaction `tx`."
  [pw tx]
  (let [db (d/as-of (d/db (:conn pw)) tx)
        rows (d/q '[:find ?name ?img ?st ?mem
                    :where [?e :ctr/name ?name]
                           [?e :ctr/image ?img]
                           [?e :ctr/status ?st]
                           [?e :ctr/memory ?mem]]
                  db)]
    (into {} (map (fn [[nm img st mem]]
                    [nm {:image img :status st :memory mem}])
                  rows))))

(defn algebraic-diff-between
  "Compute the exact `datom.db.multiverse/temporal-diff` between two multiverse
   transactions (e.g., tx-healthy vs tx-broken)."
  [pw mv-tx-a mv-tx-b]
  (mv/temporal-diff (:mv pw) mv-tx-a mv-tx-b))

;; ---------------------------------------------------------------------------
;; 6. 4-Axis Moldable Inspection (`clojure.datafy` + `nav`)
;; ---------------------------------------------------------------------------

(defn datafy-container
  "Return a Datafiable, Navigable, Moldable container handle with 4-axis `nav`:
     - Structural: `:networks`, `:mounts`, `:env`
     - Causal:     `:blast-radius`, `:dependents`
     - Bitemporal: `[:as-of tx]`
     - Epistemic:  `:speculative-stop`"
  [pw cname]
  (let [db (d/db (:conn pw))
        ent (d/entity db [:ctr/name cname])
        pulled (when ent (d/pull db '[*] (:db/id ent)))
        blast (blast-radius-of pw cname)
        data {:datom.inspect/kind :podman/container
              :name cname
              :id (:ctr/id pulled)
              :image (:ctr/image pulled)
              :status (:ctr/status pulled)
              :memory (:ctr/memory pulled)
              :privileged? (:ctr/privileged? pulled)
              :ports (vec (or (:ctr/host-port pulled) []))
              :networks (vec (or (:ctr/network pulled) []))
              :depends-on (vec (or (:ctr/depends-on pulled) []))
              :blast-radius blast}
        nav-fn (fn [_coll k v]
                 (cond
                   (= k :blast-radius) blast
                   (= k :dependents) (:direct-and-transitive-dependents blast)
                   (and (vector? k) (= :as-of (first k))) (get (snapshot-as-of pw (second k)) cname)
                   :else v))]
    (with-meta data
      {'clojure.core.protocols/datafy (fn [_] data)
       'clojure.core.protocols/nav nav-fn
       :ec.inspect/views [:summary :blast-radius :hiccup]
       :ec.inspect/view
       (fn [view-kw _opts]
         (case view-kw
           :blast-radius blast
           :hiccup [:stack {:gap :tight}
                    [:text {:type :title} (str "Container: " cname)]
                    [:text {:type :mono} (str "Image: " (:image data) " | Status: " (name (or (:status data) :unknown)))]
                    [:text {:type :caption} (str "Blast radius: " (:affected-count blast) " dependents")]]
           data))})))
