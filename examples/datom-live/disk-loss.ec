(ns example.disk-loss
  (:require [examples.datom-live.desk :as desk] [integrations.sync.ownership :as gate]
            [gateway.client :as api] [integrations.preview :as access]
            [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.change.dbsp.grouped :as g] [datom.replica.attributes :as a]
            [datom.replica.exchange :as exchange] [datom.replica.repair :as repair]
            [datom.replica.ballot :as vote] [datom.replica.routing :as route]))

;; Distinct temporary stores simulate failure domains. Only the synthetic
;; assignment log crosses offices. Each opens its own private dashboard.
(def root (store/fresh-path ".disk-loss"))
(def p desk/assignments)
(defn open [n schema]
  (d/connect-with (disk/open (str root n) {:layout :paged-ranges}) schema))
(defn erase! [name]
  (doseq [suffix ["" ".blobs"]] (ec.io.files/rm-rf (str root name suffix))))
(defn member [c id]
  (assoc (route/local c p id id) :repair-source [id 1]))
(defn copies [out epoch nodes]
  (route/client out p "desk" (fn [] {:epoch epoch :nodes nodes}) 2))
(defn missing? [f]
  (= :insufficient-copies (try (f) (catch e (:kind (ex-data e))))))

(defn with-dashboard [dir owner tasks client f]
  (let [ledger (access/open-ledger)
        facts (open (str owner "-facts") a/schema) view (open (str owner "-view") g/schema)]
    (try
      (let [host (desk/bind-host ledger)
            authority (gate/resolver dir "feed" p "operator" owner tasks client)
            [_ queue send!] (desk/authorized ledger host tasks (partial desk/project! facts view) authority)]
        (desk/approve! ledger host)
        (f (fn [] (send! (queue) nil))))
      (finally (doseq [c [ledger facts view]] (d/close! c))))))

(defn original! [dir]
  (let [east (open "east" route/schema) west (open "west" route/schema)
        out (open "east-out" route/schema)
        client (copies out 1 [(member east "east") (member west "west")])
        promote #(gate/assign-through! dir "feed" p "operator" nil "east" east 1 client)]
    (try
      (desk/assign! east "one" "call" "Ada")
      (desk/assign! east "two" "visit" "Lin")
      (desk/assign! west "offline" "mail" "Ada")
      (assert (missing? promote))
      (desk/pull! west east "east")
      (let [start (promote)]
        (with-dashboard dir "east" east client
          (fn [read!]
            (assert (= [[2 1] [1 1]] (:edits (read!))))
            (desk/assign! east "move" "visit" "Ada")
            (let [frame (read!)]
              (assert (= ["clear" []] [(:kind frame) (:edits frame)])))
            (assert (= start (gate/current! dir "feed" p "operator")))
            (println "Only one copy of the change. Dashboard withheld.")
            (desk/pull! west east "east")
            (assert (= [[2 0] [1 2]] (:edits (read!))))
            (println "West confirmed the full East history. Two tasks available."))))
      (finally (doseq [c [east west out]] (d/close! c))))))

(defn recover! [dir]
  (let [west (open "west" route/schema) spare (open "spare" route/schema)
        out (open "west-out" route/schema)
        socket (str root ".sock")
        [status listener] (ec.io.net/listen-unix socket :line)
        pages (repair/serve west p "west" 1)
        confirm (repair/serve-restoring spare p ["west" 1] ["spare" 1] (fn [_ _] pages) 2 32768)
        listen #(Task/async (fn [] (exchange/serve-page! confirm listener)))
        peer (route/remote-copy "spare" "spare" 1 (exchange/page-client socket))
        client (copies out 2 [(member west "west") peer])
        prior (gate/current! dir "feed" p "operator")
        promote #(gate/assign-through! dir "feed" p "operator" prior "west" west 1 client)]
    (try
      (assert (= :ok status))
      (assert (= 3 (get-in prior [:through :high])))
      (assert (= {"call" "Ada" "visit" "Ada" "mail" "Ada"} (:links (desk/sample west))))
      ;; Each promotion attempt lets the spare pull at most two edits.
      (let [job (listen)]
        (assert (missing? promote))
        (assert (= :sent (Task/await job 15000)))
        (assert (= 2 (:high (a/head (a/snapshot! spare p) p))))
        (println "The spare has two edits. Promotion still requires all four."))
      (let [job (listen) next (promote)]
        (assert (= :sent (Task/await job 15000)))
        (assert (= 4 (get-in next [:through :high])))
        (assert (= (:through next) (a/head (a/snapshot! spare p) p))))
      (with-dashboard dir "west" west client
        (fn [read!]
          (assert (= [[2 0] [1 3]] (:edits (read!))))
          (println "West and the spare cover all four edits including the offline task.")))
      (finally
        (ec.io.net/close listener)
        (ec.io.files/rm-rf socket)
        (doseq [c [west spare out]] (d/close! c))))))

(def names ["a" "b" "c"])
(let [group (vote/gateway-group "desk" names) voters (mapv #(open % vote/schema) names)
      peers (mapv vote/local voters names)]
  (try
    (doseq [i (range 3)] (vote/enroll! (nth voters i) group (nth names i)))
    (with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)}) api/call desk/reply]
      (original! (vote/directory group (subvec peers 0 2)))
      (doseq [name ["east" "east-out" "east-facts" "east-view"]]
        (erase! name)
        (assert (not (ec.io.files/exists? (str root name)))))
      (println "Deleted East's temporary stores. Recovering from West and another voting pair.")
      (recover! (vote/directory group (subvec peers 1 3))))
    (finally
      (doseq [v voters] (d/close! v))
      (doseq [name (into names ["east" "west" "spare" "east-out" "west-out"
                               "east-facts" "east-view" "west-facts" "west-view"])]
        (erase! name)))))
