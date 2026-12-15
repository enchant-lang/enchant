(ns datom.separate-hosts-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.generation :as route] [dev.verify.model :as model]))

(def root (store/fresh-path ".hosts"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))


(defn attempt [f] (try (f) (catch e (:kind (ex-data e)))))
(defn lose-fence-reply! [f]
  (let [handoff log/handoff!]
    (with-redefs [log/handoff!
                  (fn [out stream n previous owner]
                    (handoff out stream n previous owner)
                    (throw (ex-info "lost" {:kind :lost})))]
      (assert (= :lost (attempt f))))))

(defn check! [mode]
  (let [path #(str (name mode) %)
        src (open (path "src") a/schema) view (open (path "view") g/schema)
        old (open (path "old") sub/schema) fresh (open (path "fresh") sub/schema)
        dir (open (path "dir") route/schema)]
    (try
      (let [writer (log/handoff! old "counts" 0 nil "old")
            importer (log/handoff! fresh "counts" 0 nil "import")
            start (route/start! dir feed "a" old writer)
            edit! (fn [id ops]
                    (a/accept! src policy (a/prepare (d/db src) policy id ops))
                    (g/advance! src view query 8 16384 nil))
            publish! #(sub/advance! old writer feed src view [] nil)
            _ (edit! "one" [["v" :owner :put "Ada"] ["Ada" :status :put "free"]])
            _ (publish!)
            offer (route/offer! dir feed start old "b")
            reserve! #(route/reserve! dir feed offer "b" fresh importer src view [] nil)]
        (assert (= :handoff-pending (attempt #(route/recover! dir feed {"a" old "b" fresh}))))
        (assert (= :unconfirmed (attempt #(route/reserved-changes! dir feed offer fresh nil 1))))
        (assert (= :diverged (attempt reserve!)))
        (assert (= :duplicate-store (attempt #(route/reserve! dir feed offer "b" old writer src view [] nil))))
        (sub/accept-page! fresh importer feed (sub/page! old feed 0 1))
        (edit! "two" [["Ada" :status :put "busy"]])
        (lose-fence-reply! reserve!)
        (assert (= offer (route/status! dir feed)))
        (if (= mode :withdraw)
          (let [decision (route/withdraw! dir feed offer)]
            (assert (= :route-changed (attempt reserve!)))
            (assert (= decision (route/recover! dir feed {"a" old})))
            (assert (= 2 (publish!))))
          (let [reserved (reserve!)
                finish! #(route/retire! dir feed reserved old)
                read! #(route/reserved-changes! dir feed reserved fresh nil 8)]
            (assert (= :route-changed (attempt #(route/withdraw! dir feed offer))))
            (assert (= :route-changed (attempt #(route/withdraw! dir feed reserved))))
            (assert (= :wrong-store (attempt #(route/retire! dir feed reserved fresh))))
            (assert (= :writer-fenced (attempt #(sub/mirror-cursor! fresh importer feed))))
            (if (= mode :race) (publish!) (lose-fence-reply! finish!))
            (assert (= [{"free" 1}] (mapv :changes (read!))))
            ;; Resolve the route between reading rows and returning them.
            (let [read-rows sub/confirmed-changes!]
              (with-redefs [sub/confirmed-changes!
                            (fn [out plan after ack limit]
                              (let [rows (read-rows out plan after ack limit)]
                                (finish!)
                                rows))]
                (assert (= :route-changed (attempt read!)))))
            (let [decision (route/status! dir feed reserved)
                  active (:active decision)
                  winner (if (= mode :race) "a" "b")]
              (assert (= winner (:name active)))
              (assert (= :route-changed (attempt read!)))
              (assert (= :route-changed (attempt finish!)))
              (assert (= decision (route/recover! dir feed (if (= mode :race) {"a" old} {"b" fresh}) start)))
              (when (= mode :move)
                (assert (= :writer-fenced (attempt publish!)))
                (assert (= 2 (sub/advance! fresh (:token active) feed src view [] nil)))))))
        true)
      (finally
        (doseq [c [src view old fresh dir]] (d/close! c))
        (doseq [n ["src" "view" "old" "fresh" "dir"] ext ["" ".blobs"]]
          (ec.io.files/rm-rf (str root (path n) ext)))))))

(let [proof (model/forall (model/gen-elements [:move :race :withdraw]) check! {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 3 (:tried proof))))
