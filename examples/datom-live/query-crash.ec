(ns example.query-crash
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.replica.repair :as repair] [datom.replica.exchange :as exchange]
            [datom.replica.audit :as audit] [datom.change.dbsp.grouped :as g]))

;; Two native runtimes with separate stores. Only repair pages cross the socket.
(def phase (ec.sys/env "DATOM_QUERY_PHASE"))
(def policy (a/causal-plan "office" {:owner :register :calendar :register}))
(def query (g/plan policy "tasks" :owner :calendar))
(def labels ["free" "busy" "away"])
(defn path [name] (str (ec.sys/env "DATOM_QUERY_DIR") "/" name))
(defn open [name schema]
  (d/connect-with (disk/open (path name) {:layout :paged-ranges}) schema))
(defn signal! [name] (ec.io.files/write (path name) "ready"))
(defn wait! [name]
  (loop []
    (when-not (ec.io.files/exists? (path name))
      (ec.system.process/sleep 25)
      (recur))))
(defn listen! []
  (let [[status listener] (ec.io.net/listen-unix (path "source.sock") :line)]
    (assert (= :ok status))
    (signal! "listening")
    listener))
(defn pull! [facts peer]
  (let [fetch (exchange/page-client (path "peer.sock"))
        result (repair/round! facts policy (fn [_ _] fetch) peer 1 8 32768)]
    (assert (zero? (:pending result)))))
(defn write! [facts nonce ops]
  (a/accept! facts policy (a/prepare (d/db facts) policy nonce ops)))
(defn seed! [facts view office status]
  (write! facts "seed" [["one" :owner :put "Ada"] ["Ada" :calendar :put "free"]
                        ["Lin" :calendar :put "busy"]])
  (write! facts office [["Ada" :calendar :put status]])
  (g/advance! facts view query 2 32768 nil))

(defn check! [view position high counts]
  (let [result (g/read! view query labels high)]
    (assert (= position (:position result)))
    (assert (= high (get-in result [:through :high])))
    (assert (= counts (mapv (:counts result) labels)))))

(defn finish! [facts view]
  (let [db (a/snapshot! facts policy)
        audit (audit/compare-cut db policy)
        answer (g/read! view query labels 6)]
    (assert (= 6 (:high (a/head db policy))))
    (assert (= (a/head db policy) (:through answer)))
    (assert (= #{} (:conflicts audit)))
    (assert (= #{["one" :owner "Ada"] ["two" :owner "Lin"] ["three" :owner "Ada"]
                 ["Ada" :calendar "free"] ["Lin" :calendar "busy"]} (:rows audit)))
    (assert (= {"away" 0 "busy" 1 "free" 2} (:counts answer)))
    (assert (zero? (:visited (g/advance! facts view query 8 32768 nil))))
    (loop [cursor nil counts (zipmap labels [0 0 0])]
      (if-let [change (g/next-change! view query cursor)]
        (recur (:cursor change) (merge-with + counts (:changes change)))
        (do (assert (= (:counts answer) counts))
            (assert (= (:through answer) (:through cursor)))
            (println (if (= phase "verify") "Reopened" phase) "six edits, replayed" (:position cursor) "outputs" counts))))))

(defn verify! [facts view]
  ;; Audit again after both peers exit. Equal counts alone cannot tell
  ;; whether a concurrent edit disappeared or the two histories differ.
  (finish! facts view)
  (let [page (a/changes! facts policy nil 8 32768)
        ids (into #{} (map :id) (:batches page))]
    (assert (= 6 (count ids)))
    (assert (= (:through page) (:head page)))
    (ec.io.files/write (path "edits") (a/digest (vec (sort ids))))
    (ec.io.files/write (path "order") (get-in page [:through :prefix]))))

(defn east! [facts view]
  (seed! facts view "east" "busy")
  (let [listener (listen!) serve (repair/serve facts policy "east" 1)]
    (try
      (doseq [[n name who] [[2 "two" "Lin"] [3 "three" "Ada"]]]
        (assert (= :sent (exchange/serve-page! serve listener)))
        ;; The supervisor confirms West is dead before each new write.
        (wait! (str "down-" n))
        (write! facts name [[name :owner :put who]])
        (g/advance! facts view query 1 32768 nil)
        (check! view n (inc n) [0 n 0])
        (println "East accepted task" name "while West was down")
        (signal! (str "accepted-" n)))
      (assert (= :sent (exchange/serve-page! serve listener)))
      (wait! "pull")
      (pull! facts "west")
      (g/advance! facts view query 8 32768 nil)
      (finish! facts view)
      (finally (ec.io.net/close listener)))))

(defn interrupt! [facts view]
  (let [before? (= phase "before") apply-entry log/apply!]
    (when before? (seed! facts view "west" "away"))
    (check! view 1 2 [0 0 1])
    (pull! facts "east")
    (assert (= (if before? 3 4) (:high (a/head (a/snapshot! facts policy) policy))))
    ;; Pause outside the writer. In the second run log/apply! returns
    ;; only after the receipt, counts and cursor have synced together.
    (with-redefs [log/apply! (fn [& args]
                               (when-not before? (apply apply-entry args))
                               (signal! phase)
                               (ec.system.process/sleep 180000)
                               (throw (ex-info "Supervisor missed kill point" {})))]
      (g/advance! facts view query 1 32768 nil))))

(defn west! [facts view]
  (check! view 2 3 [0 0 0])
  (let [first-page (g/next-change! view query nil)
        lost (g/next-change! view query (:cursor first-page))]
    (assert (= {"away" -1} (:changes lost)))
    (assert (= lost (g/next-change! view query (:cursor first-page))))
    (assert (nil? (g/next-change! view query (:cursor lost)))))
  (pull! facts "east")
  (g/advance! facts view query 8 32768 nil)
  (check! view 3 5 [0 1 0])
  (assert (= :conflict (:status (a/inspect (d/db facts) policy "Ada" :calendar))))
  (write! facts "resolve" [["Ada" :calendar :put "free"]])
  (g/advance! facts view query 1 32768 nil)
  (finish! facts view)
  (let [listener (listen!)]
    (try
      (assert (= :sent (exchange/serve-page! (repair/serve facts policy "west" 1) listener)))
      (finally (ec.io.net/close listener)))))

(if phase
  (let [facts (open "facts" repair/schema) view (open "view" g/schema)]
    (try
      (case phase
        "east" (east! facts view)
        "before" (interrupt! facts view)
        "after" (interrupt! facts view)
        "west" (west! facts view)
        "verify" (verify! facts view))
      (finally (d/close! view) (d/close! facts))))
  (let [[output code] (ec.sys/cmd "python3" ["examples/datom-live/query_crash.py"])]
    (println output)
    (when-not (zero? code) (throw (ex-info "Query recovery failed" {:exit code})))))
