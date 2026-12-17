(ns core.mesh-cli-test
  (:require [clojure.string :as str]
            [datom :as d]
            [datom.inspect :as dinspect]
            [datom.store.durable :as disk]
            [datom.store.segments :as segs]
            [dev.mesh :as mesh]
            [dev.test :as t]
            [rig.mesh.process :as proc]))

(let [root (str "/tmp/ec-mesh-cli-test-" (ec.sys/unique-id))
      db-dir (str root "/store")
      bak-dir (str root "/backup")
      rest-dir (str root "/restored")
      seg-dir (str root "/segments")
      schema (into dinspect/moldable-view-schema
                   (into proc/process-schema
                         [{:db/ident :cust/name :db/valueType :db.type/string :db/cardinality :db.cardinality/one}
                          {:db/ident :cust/arr  :db/valueType :db.type/long   :db/cardinality :db.cardinality/one}]))]
  (ec.io.files/mkdir-p root)
  (try
    ;; Seed a real durable Datom store + durable outbox + leveled segments on disk
    (let [st (disk/open db-dir)
          conn (d/connect-with st schema)
          r1 (d/transact! conn [{:db/id -1 :cust/name "Alice" :cust/arr 15000}
                                {:db/id -2 :cust/name "Bob"   :cust/arr 5000}])
          alice-id (get (:tempids r1) -1)
          t1 (:tx r1)
          r2 (d/transact! conn [{:db/id alice-id :cust/arr 30000}])
          t2 (:tx r2)]
      (d/close! conn)
      (disk/close! st)

      ;; Also create a valid leveled segment dir to test `ec mesh scrub --segments-dir`
      (let [s0 (segs/open seg-dir)]
        (segs/write-segment! s0 [["k1" "Alice"]] t1 0))

      ;; 1. `ec mesh status` (Loom TUI + JSON)
      (let [st-res (mesh/execute ["status" "--dir" db-dir "--node" "test-west"])
            tui-out (mesh/render-result st-res {:no-color? true})
            json-out (mesh/render-result st-res {:json? true})]
        (t/assert-eq! "status ok" (:ok st-res) true)
        (t/assert-eq! "status healthy" (:status st-res) :healthy)
        (t/assert-eq! "status TUI renders node name" (str/includes? tui-out "test-west") true)
        (t/assert-eq! "status JSON encodes valid map" (str/includes? json-out "\"status\":\"healthy\"") true))

      ;; 2. `ec mesh outbox`
      (let [ob-res (mesh/execute ["outbox" "--dir" db-dir])]
        (t/assert-eq! "outbox ok" (:ok ob-res) true)
        (t/assert-eq! "outbox empty initially" (:total ob-res) 0))

      ;; 3. `ec mesh views --define` + `ec mesh views --run` (Datom-stored Living Moldable View!)
      (let [def-res (mesh/execute ["views" "--dir" db-dir
                                   "--define" "vip"
                                   "--title" "VIP Accounts"
                                   "--query" "[:find ?n ?a :where [?e :cust/name ?n] [?e :cust/arr ?a] [(> ?a 10000)]]"])
            run-res (mesh/execute ["views" "--dir" db-dir "--run" "vip"])]
        (t/assert-eq! "views --define ok" (:ok def-res) true)
        (t/assert-eq! "views --run ok" (:ok run-res) true)
        (t/assert-eq! "views --run returns Alice 30000" (:present run-res) [["Alice" 30000]]))

      ;; 4. `ec mesh inspect` with 4-axis `--path` AND bitemporal `--as-of`!
      (let [ins-live (mesh/execute ["inspect" "--dir" db-dir
                                    "--path" (str "[:db [:entity " alice-id "]]")])
            ins-t1 (mesh/execute ["inspect" "--dir" db-dir
                                  "--as-of" (str t1)
                                  "--path" (str "[[:entity " alice-id "]]")])
            ins-stored (mesh/execute ["inspect" "--dir" db-dir "--view" "stored/vip"])]
        (t/assert-eq! "inspect live Alice ARR is 30000" (get-in ins-live [:attrs :cust/arr]) 30000)
        (t/assert-eq! "inspect bitemporal as-of t1 Alice ARR is 15000" (get-in ins-t1 [:attrs :cust/arr]) 15000)
        (t/assert-eq! "inspect renders Datom-stored living view tab :stored/vip" (:present ins-stored) [["Alice" 30000]]))

      ;; 5. `ec mesh backup` + `ec mesh restore --tx t1` (PITR!)
      (let [bak-res (mesh/execute ["backup" "--dir" db-dir "--out" bak-dir])
            rest-res (mesh/execute ["restore" "--from" bak-dir "--out" rest-dir "--tx" (str t1)])]
        (t/assert-eq! "backup ok & SHA-256 verified" (:ok bak-res) true)
        (t/assert-eq! "restore at t1 ok" (:ok rest-res) true)
        (let [rst-st (disk/open rest-dir)
              rst-c (d/connect-with rst-st)
              rows (d/q '[:find ?n ?a :where [?e :cust/name ?n] [?e :cust/arr ?a]] (d/db rst-c))]
          (d/close! rst-c)
          (disk/close! rst-st)
          (t/assert-eq! "restored PITR store has Alice @ 15000 (t1)" rows #{["Alice" 15000] ["Bob" 5000]})))

      ;; 6. `ec mesh scrub` (both durable store AND leveled segments!)
      (let [sc-db (mesh/execute ["scrub" "--dir" db-dir])
            sc-seg (mesh/execute ["scrub" "--segments-dir" seg-dir])]
        (t/assert-eq! "scrub durable store ok" (:ok sc-db) true)
        (t/assert-eq! "scrub leveled segments ok" (:ok sc-seg) true)))
    (finally
      (try (ec.io.files/rm-rf root) (catch _ nil)))))

(println "ALL EC MESH CLI TESTS PASSED")
