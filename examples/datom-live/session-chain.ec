(ns example.session-chain
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.routing :as r]
            [datom.replica.repair :as repair] [datom.change.dbsp.grouped :as g]))

;; Independent private stores. A worker must see both the assignment
;; and the calendar edit before answering the session's query.
(def p (a/causal-plan "schedule" {:owner :register :calendar :register}))
(def q (g/plan p "by-calendar" :owner :calendar))
(def root (store/fresh-path ".session"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def east (open "east" repair/schema))
(def west (open "west" repair/schema))
(def out (open "out" r/schema))
(def view (open "view" g/schema))
(def members (atom {:epoch 1 :nodes [(r/local east p "east" "A")]}))
(def client (r/client out p "dispatch" (fn [] @members) 1))
(defn answer [] (r/read-view! client [] (fn [_] (g/read! view q ["free"] 0))))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))

(try
  (let [base (a/snapshot! east p)
        one (r/stage-next! client base "assign" [["job" :owner :put "Ada"]])
        two (r/stage-next! client base "calendar" [["Ada" :calendar :put "free"]])]
    (assert (= one (:id (r/deliver! client))))
    (assert (= two (:id (r/deliver! client))))
    (assert (= [two] (:floor (r/status client))))
    (println "Two writes confirmed. The session carries one edit ID.")
    (reset! members {:epoch 2 :nodes [(r/local west p "west" "B")]})
    (let [last-edit (a/event (d/db east) two)
          serve (repair/serve east p "east" 1)
          pull! (fn [] (repair/round! west p (fn [_ _] serve) "east" 1 1 8192))]
      (assert (= one (:after last-edit)))
      (assert (= :missing-parent (refused #(a/accept! west p last-edit))))
      (println "West refused the second write until the first arrived.")
      (assert (= 1 (:pending (pull!))))
      (g/advance! west view q 1 8192 nil)
      (assert (= 0 (:pending (pull!))))
      (assert (= :unavailable (refused answer)))
      (println "The source caught up. Its query worker is still behind.")
      (g/advance! west view q 1 8192 nil)
      (let [result (answer)]
        (assert (= {"free" 1} (get-in result [:view :counts])))
        (println "Serving from" (:node result) (get-in result [:view :counts])))))
  (finally
    (doseq [c [east west out view]] (d/close! c))
    (doseq [name ["east" "west" "view" "out"] suffix ["" ".blobs"]]
      (ec.io.files/rm-rf (str root name suffix)))))
