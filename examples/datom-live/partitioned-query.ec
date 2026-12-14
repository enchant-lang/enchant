(ns example.partitioned-query
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as repair]
            [datom.replica.apply :as log] [datom.change.dbsp.grouped :as g]
            [datom.change.dbsp.subscription :as sub]))

;; Each office owns its own writable facts and private query. Only the
;; dashboard feed has one active publisher. No external API is contacted.
(def p (a/causal-plan "office" {:owner :register :calendar :register}))
(def q (g/plan p "work" :owner :calendar))
(def feed (sub/plan q "dashboard" ["free" "busy" "away"]))
(def zeroes {"free" 0 "busy" 0 "away" 0})
(def root (store/fresh-path ".offices"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(defn edit! [c nonce ops]
  (:id (a/accept! c p (a/prepare (d/db c) p nonce ops))))
(defn pull! [to from name]
  (let [serve (repair/serve from p name 1)]
    (loop []
      (when (pos? (:pending (repair/round! to p (fn [_ _] serve) name 1 2 32768)))
        (recur)))))

;; Independent oracle. Conflicted registers have no visible value.
(defn recount [db]
  (transduce
    (keep (fn [task]
            (when-let [person (:value (a/inspect db p task :owner))]
              (:value (a/inspect db p person :calendar)))))
    (completing (fn [counts label] (update counts label inc)))
    zeroes ["one" "two" "three" "four"]))

(defn refresh! [source view size]
  (loop []
    (let [tick (g/advance! source view q size 32768 nil)]
      (if (pos? (:pending tick)) (recur)
        (let [db (a/snapshot! source p)
              counts (:counts (g/read! view q (:groups feed) (:high (a/head db p))))]
          (assert (= (recount db) counts))
          counts)))))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))

(defn resolve-calendar! [west v east x]
  ;; A human chooses a value after seeing both proposals.
  (let [choice (edit! west "decision" [["Ada" :calendar :put "free"]])
        final (refresh! west v 1)]
    (pull! east west "west")
    (assert (:duplicate (a/accept! east p (a/event (d/db west) choice))))
    (assert (= final (refresh! east x 8) {"busy" 2 "free" 2 "away" 0}))
    (println "After resolution and repeat delivery" final)
    [choice final]))

(defn replay! [out expected]
  ;; The cursor belongs to the feed. Local query positions differ.
  (loop [cursor nil totals zeroes changes []]
    (if-let [page (sub/next-change! out feed cursor)]
      (recur (:cursor page) (merge-with + totals (:changes page))
             (conj changes (:changes page)))
      (do (assert (= [{"busy" 3} {"busy" -1} {"free" 2}] changes))
          (assert (= expected totals))
          (println "Signed dashboard changes" changes)))))

(let [east (open "east" repair/schema) west (open "west" repair/schema)
      x (open "x" g/schema) out (open "feed" sub/schema)
      token (log/handoff! out "dashboard" 0 nil "east")]
  (try
    (edit! east "start" [["one" :owner :put "Ada"] ["two" :owner :put "Ada"]
                         ["Ada" :calendar :put "free"] ["Lin" :calendar :put "busy"]])
    (pull! west east "east")
    ;; The link is down. Each office updates its own query.
    (let [left (edit! east "left" [["two" :owner :put "Lin"] ["Ada" :calendar :put "busy"]
                                    ["three" :owner :put "Ada"]])
          right (edit! west "right" [["one" :owner :put "Lin"] ["Ada" :calendar :put "away"]
                                      ["four" :owner :put "Ada"]])
          first-counts (refresh! east x 1)
          y (open "y" g/schema)]
      (try
        (println "Offline. East" first-counts "West" (refresh! west y 8))
        (assert (= 1 (sub/advance! out token feed east x [left] nil)))
        (finally (d/close! y)))
      ;; Repair the facts while the West query worker is stopped.
      (pull! west east "east")
      (pull! east west "west")
      (let [v (open "y" g/schema) via ["east" 1]
            ready (fn [] (sub/ready! out token feed west v [left right] via))]
        (try
          (assert (= :behind (refused ready)))
          (println "West has both edits. Its restarted query must catch up.")
          (let [merged (refresh! west v 8)
                next-token (log/handoff! out "dashboard" (ready) token "west")]
            (assert (= :conflict (:status (a/inspect (d/db west) p "Ada" :calendar))))
            (assert (= (assoc zeroes "busy" 2) merged (refresh! east x 1)))
            (assert (not= (a/head (d/db west) p) (a/head (d/db east) p)))
            (assert (= :writer-fenced (refused #(sub/advance! out token feed east x [] nil))))
            (assert (= 2 (sub/advance! out next-token feed west v [left right] via)))
            (println "Both offices withhold Ada's tasks." merged)
            (let [[choice final] (resolve-calendar! west v east x)]
              (assert (= 3 (sub/advance! out next-token feed west v [choice] nil)))
              (replay! out final)))
          (finally (d/close! v)))))
    (finally
      (doseq [c [east west x out]] (d/close! c))
      (doseq [name ["east" "west" "x" "y" "feed"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))
