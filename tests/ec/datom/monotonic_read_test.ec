(ns datom.monotonic-read-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.routing :as route] [datom.replica.attributes :as a]
            [datom.replica.repair :as repair] [datom.change.dbsp.grouped :as g]))

(def root (store/fresh-path ".monotonic"))
(defn open [suffix schema]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) schema))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))

(let [p (a/causal-plan "desk" {:owner :register :status :register})
      query (g/plan p "counts" :owner :status)
      x (open "x" repair/schema) y (open "y" repair/schema)
      view (open "view" g/schema) out (open "out" route/schema)
      east (route/local x p "east" "a") west (route/local y p "west" "b")
      dir (atom {:epoch 1 :nodes [east]})
      c (route/client out p "reader" (fn [] @dir) 1)
      read-view (fn [_] (g/read! view query ["free"] 0))
      serve (repair/serve x p "east" 7)
      via ["east" 7]
      first-edit (a/prepare (d/db x) p "task" [["task" :owner :put "Ada"] ["Ada" :status :put "free"]])
      second-edit (a/prepare (d/db x) p "task2" [["task2" :owner :put "Ada"]])]
  (try
    ;; This session has never written anything. Its first read observed
    ;; another session's task. An equal local count alone proves nothing.
    (a/accept! x p first-edit)
    (a/accept! y p second-edit)
    (let [prior (:through (route/read! c []))
          follow (fn [] (route/read! c [] prior via))
          counts (fn [] (route/read-view! c [] read-view prior via))]
      (assert (= 1 (:high prior)))
      (assert (= :bad-floor (refused #(route/read! c [] nil via))))
      (reset! dir {:epoch 2 :nodes [west east]})
      (assert (= "east" (:node (follow))))
      (reset! dir {:epoch 3 :nodes [west]})
      (assert (= :unavailable (refused follow)))
      (a/accept! x p second-edit)
      (a/accept! y p first-edit)
      (assert (= :unavailable (refused follow)))
      (g/advance! y view query 1 8192 nil)
      (repair/round! y p (fn [_ _] serve) "east" 7 2 8192)
      (assert (= "west" (:node (follow))))
      (assert (= :unavailable (refused #(route/read! c [] prior ["east" 3]))))
      (assert (= :unavailable (refused #(route/read! c [] prior nil))))
      (assert (= :unavailable (refused counts)))
      (g/advance! y view query 1 8192 nil)
      (let [answer (counts) cut (:through answer)]
        (assert (= {"free" 2} (get-in answer [:view :counts])))
        (assert (= cut (get-in answer [:view :through]) (:through (follow))))
        (assert (= cut (:through (route/read! c [] cut nil))))
        (assert (= :unavailable (refused #(route/read! c [] (assoc cut :high 3) via))))
        (assert (= :unavailable (refused #(route/read! c [] (assoc cut :prefix (a/digest ["wrong"])) via))))))
    (finally
      (doseq [c [x y view out]] (d/close! c))
      (doseq [name ["x" "y" "view" "out"] suffix ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name suffix))))))
