(ns ec.compiler.ecimg-datom-rig-test
  "Verify compiled .ecimg images (both shaken and unshaken) can initialize
   Datom (in-memory & durable) and Rig in a fresh OS process without
   `expected native resource`, `#resource` serialization failure, or shaken
   protocol method loss.")

(let [tmp     (str (ec.sys/tmp-dir) "/ec-ecimg-datom-" (ec.sys/pid) "-" (ec.sys/unique-id))
      src     (str tmp "/app.ec")
      fd-src  (str tmp "/bad-fd.ec")
      img-u   (str tmp "/unshaken.ecimg")
      img-s   (str tmp "/shaken.ecimg")
      img-fd  (str tmp "/bad-fd.ecimg")
      db-dir  (str tmp "/durable-db")
      fd-file (str tmp "/open.txt")
      ec-bin  (or (ec.sys/env "ENCHANT_NATIVE_BIN")
                  (let [local (str (ec.sys/cwd) "/runtime/target/release/enchant-native")]
                    (when (ec.io.files/file? local) local))
                  (ec.sys/find-exec "ec"))
      core-p  (str (ec.sys/cwd) "/runtime/bootstrap/core.ec")
      env-map {"ENCHANT_CORE" core-p
               "ENCHANT_NO_UPDATE_CHECK" "1"}]
  (assert (some? ec-bin) "ec binary not found")
  (try
    (ec.io.files/mkdir-p tmp)
    (ec.io.files/write fd-file "fd-probe")
    (ec.io.files/write
      src
      (str "(ns ecimg.datom-rig-probe\n"
           "  (:require [datom]\n"
           "            [datom.store.durable :as durable]\n"
           "            [proc.table :as ptable]\n"
           "            [rig]\n"
           "            [rig.store :as rstore]))\n\n"
           "(defn model-check-only [] :model-ok)\n\n"
           "(datom/deftx rename-item [_db eid label]\n"
           "  [[:db/add eid :item/name label]])\n\n"
           "(def shared-lock (ec.system.process/lock))\n"
           "(ec.system.process/with-lock shared-lock (fn [] :prewarmed))\n\n"
           "(defn- lock-cell-a [] (:cell shared-lock))\n"
           "(defn- lock-cell-b [] (:cell shared-lock))\n\n"
           "(defn run-all [dir]\n"
           "  ;; 1. Empty schema connect (exact repro for `expected native resource`)\n"
           "  (let [c0 (datom/connect [])]\n"
           "    (assert (some? c0))\n"
           "    (datom/close! c0))\n"
           "  ;; 2. In-memory schema + transact + deftx quoted symbol call + Datalog query\n"
           "  (let [c1 (datom/connect [{:db/ident :item/name\n"
           "                            :db/valueType :db.type/string\n"
           "                            :db/cardinality :db.cardinality/one}])\n"
           "        r1 (datom/transact! c1 [{:db/id -1 :item/name \"alpha\"}])\n"
           "        eid (get (:tempids r1) -1)]\n"
           "    (datom/transact! c1 [['ecimg.datom-rig-probe/rename-item eid \"beta\"]])\n"
           "    (let [rows (datom/q '[:find ?n :where [?e :item/name ?n]] (datom/db c1))]\n"
           "      (assert (= #{[\"beta\"]} (set rows)) (str \"bad rows: \" rows)))\n"
           "    (datom/close! c1))\n"
           "  ;; 3. Durable store + Rig store connection\n"
           "  (let [st (durable/open dir)\n"
           "        c2 (datom/connect-with st [{:db/ident :node/id\n"
           "                                    :db/valueType :db.type/string\n"
           "                                    :db/cardinality :db.cardinality/one}])]\n"
           "    (datom/transact! c2 [{:db/id -1 :node/id \"n1\"}])\n"
           "    (let [rows (datom/q '[:find ?id :where [_ :node/id ?id]] (datom/db c2))]\n"
           "      (assert (= #{[\"n1\"]} (set rows))))\n"
           "    (datom/close! c2))\n"
           "  (let [rc (rstore/open)]\n"
           "    (assert (some? rc))\n"
           "    (assert (map? (rstore/world (datom/db rc))))\n"
           "    (datom/close! rc))\n"
           "  ;; 4. Shared top-level ephemeral lock preserves exact identity across functions\n"
           "  (ec.system.process/with-lock shared-lock\n"
           "    (fn [] (ec.system.process/with-lock shared-lock (fn [] :reentrant))))\n"
           "  (assert (identical? @(lock-cell-a) @(lock-cell-b))\n"
           "          \"top-level lock must share one ReLock across functions\")\n"
           "  ;; 5. Isolated realm inherits Enchant boot hooks (tables + Datom work)\n"
           "  (let [iso (ec.realm/run-isolated {:reap? true}\n"
           "              (fn []\n"
           "                (assert (= :__ec_agents__ (ec.table/whereis :__ec_agents__)))\n"
           "                (assert (= :__ec_persistent_term__ (ec.table/whereis :__ec_persistent_term__)))\n"
           "                (assert (= :ec_timers (ec.table/whereis :ec_timers)))\n"
           "                (let [ic (datom/connect [])]\n"
           "                  (datom/close! ic)\n"
           "                  :iso-ok)))]\n"
           "    (assert (= :iso-ok iso)))\n"
           "  ;; 6. proc.table/hold works inside shaken .ecimg (ec.core/start bound to closure)\n"
           "  (ptable/hold :ecimg_probe_held_tbl)\n"
           "  (assert (some? (ec.table/whereis :ecimg_probe_held_tbl))\n"
           "          \"proc.table/hold must start heir+keeper inside shaken .ecimg\")\n"
           "  ;; 7. Agent registry self-heals on cold connect even if :__ec_agents__ is absent\n"
           "  (let [healed (ec.realm/run-isolated {:reap? true}\n"
           "                 (fn []\n"
           "                   (ec.table/raw-drop :__ec_agents__)\n"
           "                   (let [c3 (datom/connect [])]\n"
           "                     (assert (some? c3) \"datom/connect [] must self-heal missing :__ec_agents__\")\n"
           "                     (datom/close! c3)\n"
           "                     :healed-ok)))]\n"
           "    (assert (= :healed-ok healed)))\n"
           "  :ecimg-datom-rig-ok)\n"))
    ;; Unshaken .ecimg
    (let [[b1 c1] (ec.sys/cmd ec-bin
                              ["image" "build" src img-u "--root=ecimg.datom-rig-probe/run-all" "--no-shake"]
                              {:stderr_to_stdout true :env env-map})]
      (assert (zero? c1) (str "unshaken image build failed: " b1)))
    (let [[r1 c1] (ec.sys/cmd ec-bin
                              ["image" "run" img-u (str "(ecimg.datom-rig-probe/run-all " (pr-str (str db-dir "-u")) ")")]
                              {:stderr_to_stdout true :env env-map})]
      (assert (zero? c1) (str "unshaken image run failed: " r1))
      (assert (ec.str/contains? r1 ":ecimg-datom-rig-ok") (str "unexpected unshaken output: " r1)))

    ;; Shaken .ecimg
    (let [[b2 c2] (ec.sys/cmd ec-bin
                              ["image" "build" src img-s "--root=ecimg.datom-rig-probe/run-all" "--shake"]
                              {:stderr_to_stdout true :env env-map})]
      (assert (zero? c2) (str "shaken image build failed: " b2)))
    (let [[r2 c2] (ec.sys/cmd ec-bin
                              ["image" "run" img-s (str "(ecimg.datom-rig-probe/run-all " (pr-str (str db-dir "-s")) ")")]
                              {:stderr_to_stdout true :env env-map})]
      (assert (zero? c2) (str "shaken image run failed: " r2))
      (assert (ec.str/contains? r2 ":ecimg-datom-rig-ok") (str "unexpected shaken output: " r2)))

    ;; Shaken .ecimg whose root does NOT statically call with-lock must still keep
    ;; ec.system.process/{lock,with-lock} so ephemeral lock maps never hit raw fd_ec::with_lock
    (let [img-min (str tmp "/minimal.ecimg")
          [bm cm] (ec.sys/cmd ec-bin
                              ["image" "build" src img-min "--root=ecimg.datom-rig-probe/model-check-only" "--shake"]
                              {:stderr_to_stdout true :env env-map})]
      (assert (zero? cm) (str "minimal shaken build failed: " bm))
      (let [[rm cm2] (ec.sys/cmd ec-bin
                                 ["image" "run" img-min
                                  "(ec.system.process/with-lock {:__ec_type :ec.system.process/lock :cell (atom nil)} (fn [] :ephemeral-lock-ok))"]
                                 {:stderr_to_stdout true :env env-map})]
        (assert (zero? cm2) (str "ephemeral lock map in minimal shaken image failed: " rm))
        (assert (ec.str/contains? rm ":ephemeral-lock-ok") (str "unexpected minimal lock output: " rm))))

    ;; Fail-closed: open OS file descriptors must still be rejected by image build
    (ec.io.files/write
      fd-src
      (str "(ns ecimg.bad-fd-probe)\n"
           "(def open-fd (ec.io.fd/open " (pr-str fd-file) " :read))\n"
           "(defn main [] open-fd)\n"))
    (let [[b3 c3] (ec.sys/cmd ec-bin
                              ["image" "build" fd-src img-fd "--root=ecimg.bad-fd-probe/main" "--shake"]
                              {:stderr_to_stdout true :env env-map})]
      (assert (not (zero? c3)) (str "expected open OS fd to fail closed, got: " b3))
      (assert (ec.str/contains? b3 "unsupported native resource")
              (str "expected unsupported native resource error, got: " b3)))
    (finally
      (try (ec.io.files/rm-rf tmp) (catch _ nil)))))

:ok
