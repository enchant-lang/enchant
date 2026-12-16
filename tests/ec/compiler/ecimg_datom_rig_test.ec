(ns ec.compiler.ecimg-datom-rig-test
  "Verify compiled .ecimg images (both shaken and unshaken) can initialize
   Datom (in-memory & durable) and Rig in a fresh OS process without
   `expected native resource`, `#resource` serialization failure, or shaken
   protocol method loss.")

(let [tmp     (str (ec.sys/tmp-dir) "/ec-ecimg-datom-" (ec.sys/pid) "-" (ec.sys/unique-id))
      src     (str tmp "/app.ec")
      img-u   (str tmp "/unshaken.ecimg")
      img-s   (str tmp "/shaken.ecimg")
      db-dir  (str tmp "/durable-db")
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
    (ec.io.files/write
      src
      (str "(ns ecimg.datom-rig-probe\n"
           "  (:require [datom]\n"
           "            [datom.store.durable :as durable]\n"
           "            [rig]\n"
           "            [rig.store :as rstore]))\n\n"
           "(defn run-all [dir]\n"
           "  ;; 1. Empty schema connect (exact repro for `expected native resource`)\n"
           "  (let [c0 (datom/connect [])]\n"
           "    (assert (some? c0))\n"
           "    (datom/close! c0))\n"
           "  ;; 2. In-memory schema + transact + Datalog query\n"
           "  (let [c1 (datom/connect [{:db/ident :item/name\n"
           "                            :db/valueType :db.type/string\n"
           "                            :db/cardinality :db.cardinality/one}])]\n"
           "    (datom/transact! c1 [{:db/id -1 :item/name \"alpha\"}])\n"
           "    (let [rows (datom/q '[:find ?n :where [?e :item/name ?n]] (datom/db c1))]\n"
           "      (assert (= #{[\"alpha\"]} (set rows)) (str \"bad rows: \" rows)))\n"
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
    (finally
      (try (ec.io.files/rm-rf tmp) (catch _ nil)))))

:ok
