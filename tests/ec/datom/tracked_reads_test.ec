(ns datom.tracked-reads-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.routing :as route] [datom.replica.attributes :as a]
            [datom.replica.repair :as repair] [datom.change.dbsp.grouped :as g]))

(def root (store/fresh-path ".tracked"))
(defn open [suffix schema]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) schema))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))

(let [p (a/causal-plan "desk" {:owner :register :status :register})
      query (g/plan p "counts" :owner :status)
      x (open "x" repair/schema) y (open "y" repair/schema)
      view (open "view" g/schema)
      east (assoc (route/local x p "east" "a") :repair-source ["east" 7])
      west (assoc (route/local y p "west" "b") :repair-source ["west" 9])
      dir (atom {:epoch 1 :nodes [east]})
      client (fn [out] (route/client out p "reader" (fn [] @dir) 1))
      first-edit (a/prepare (d/db x) p "task" [["task" :owner :put "Ada"] ["Ada" :status :put "free"]])
      second-edit (a/prepare (d/db x) p "task2" [["task2" :owner :put "Ada"]])]
  (try
    (a/accept! x p first-edit)
    (a/accept! y p second-edit)
    (let [out (open "out" route/schema) c (client out)]
      (try
        (route/track-reads! c)
        (let [answer (route/read! c []) basis (d/basis-t (d/db out))]
          (assert (= {:through (a/head (d/db x) p) :via ["east" 7]} (:observation answer)))
          (assert (= (:observation answer) (route/track-reads! c)))
          (assert (= (:through answer) (:through (route/read! c []))))
          (assert (= basis (d/basis-t (d/db out))))
          (reset! dir {:epoch 1 :nodes [(assoc east :repair-source ["east" 8])]})
          (assert (= :membership-regression (refused #(route/read! c [])))))
        (finally (d/close! out))))
    ;; Reconstruct the client without calling track-reads! again.
    (let [out (open "out" route/schema) c (client out)
          read-view (fn [] (route/read-view! c [] (fn [_] (g/read! view query ["free"] 0))))
          serve (repair/serve x p "east" 7)]
      (try
        (reset! dir {:epoch 2 :nodes [west]})
        (assert (= :unavailable (refused #(route/read! c []))))
        (a/accept! x p second-edit)
        (a/accept! y p first-edit)
        (g/advance! y view query 1 8192 nil)
        (assert (= :unavailable (refused #(route/read! c []))))
        (repair/round! y p (fn [_ _] serve) "east" 7 2 8192)
        (assert (= :unavailable (refused read-view)))
        (g/advance! y view query 1 8192 nil)
        (let [answer (read-view)]
          (assert (= {"free" 2} (get-in answer [:view :counts])))
          (assert (= {:through (a/head (d/db y) p) :via ["west" 9]}
                     (:observation answer) (:observation (route/status c)))))
        ;; A delayed response captures slot 2. While it is in flight
        ;; another reader advances the same session to slot 3.
        (let [late (assoc west :read
                     (fn [floor]
                       (let [old ((:read west) floor)]
                         (reset! dir {:epoch 2 :nodes [west]})
                         (a/accept! y p (a/prepare (d/db y) p "more" [["task3" :owner :put "Ada"]]))
                         (assert (= 3 (get-in (route/read! (client out) []) [:through :high])))
                         old)))]
          (reset! dir {:epoch 2 :nodes [late]})
          (assert (= :unavailable (refused #(route/read! c []))))
          (assert (= 3 (get-in (route/status c) [:observation :through :high])))
          (assert (= :unavailable (refused read-view))))
        ;; The final directory recheck already succeeded. Another
        ;; reader wins the session update immediately before our turn.
        (let [commit route/remember! won (atom false)]
          (a/accept! y p (a/prepare (d/db y) p "four" [["task4" :owner :put "Ada"]]))
          (with-redefs [route/remember!
                        (fn [client before next]
                          (when-not @won
                            (reset! won true)
                            (a/accept! y p (a/prepare (d/db y) p "five" [["task5" :owner :put "Ada"]]))
                            (assert (= 5 (get-in (route/read! client []) [:through :high]))))
                          (commit client before next))]
            (assert (= :unavailable (refused #(route/read! c [])))))
          (assert @won)
          (assert (= 5 (get-in (route/status c) [:observation :through :high]))))
        (finally (d/close! out))))
    (finally
      (doseq [c [x y view]] (d/close! c))
      (doseq [name ["x" "y" "view" "out"] suffix ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name suffix))))))
