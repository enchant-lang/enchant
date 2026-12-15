(ns example.dashboard
  (:require [datom :as d] [datom.query.live :as live] [live.app :as app]))

;; Only local, synthetic data. All tabs share one board and writer lock.
(def conn (d/connect [{:db/ident :team :db/valueType :db.type/string}
                      {:db/ident :size :db/valueType :db.type/long}
                      {:db/ident :done :db/valueType :db.type/boolean}]))
(def query '[:find ?team (sum ?n) :with ?id
             :where [?id :size ?n] [?id :team ?team] [:not [?id :done true]]])
(def initial [{:db/id 10 :team "North" :size 8 :done false}
              {:db/id 11 :team "North" :size 5}
              {:db/id 12 :team "South" :size 3}])
(d/transact! conn initial)
(def current (atom (live/materialize (d/db conn) query)))
(def lock (ec.system.process/lock))
(defn change! [action]
  (ec.system.process/with-lock lock
    (fn []
      (let [job (d/entity (d/db conn) 10)
            op (case action
                 :move {:db/id 10 :team (if (= "North" (:team job)) "South" "North")}
                 :toggle {:db/id 10 :done (not (:done job))})
            report (d/transact! conn [op])
            result (live/advance @current report)]
        (assert (live/verify! result (:db-after report)))
        (reset! current result)
        {:ok true}))))
(defn world [& _]
  (ec.system.process/with-lock lock
    (fn []
      {:job (d/entity (d/db conn) 10)
       :result (select-keys @current [:basis :rows :added :removed :visited])})))
(defn bar [label n color]
  [:section {:style "padding:18px 0"}
   [:div {:style "display:flex;align-items:baseline;justify-content:space-between"}
    [:strong label] [:strong {:id label :style "font:600 28px monospace"} (str n)]]
   [:div {:style "background:#edf1f2;border-radius:7px;margin-top:10px"}
    [:div {:style (str "height:14px;border-radius:7px;transition:width .25s;background:" color
                       ";width:" (* 6 n) "%")}]]])
(defn action [id name intent]
  [:button {:id id :on-click [:intent intent {}]
            :style "border:0;background:#193b36;color:white;padding:12px 18px;border-radius:8px;font:600 15px system-ui;cursor:pointer"}
   name])
(defn page [{:keys [worlds]}]
  (let [{:keys [job result]} worlds scores (into {} (:rows result))]
    [:main {:style "max-width:660px;margin:6vh auto;padding:24px;font:16px/1.5 system-ui;color:#152d2c"}
     [:header {:style "display:flex;justify-content:space-between;font:600 13px monospace;color:#167361"}
      [:span "ENCHANT   /   DATOM"] [:span (str "BASIS " (:basis result))]]
     [:h1 {:style "font:650 38px system-ui;letter-spacing:-1.5px"} "Open work by team"]
     [:p "Move the eight-point job or mark it done. The same query stays live."]
     (bar "North" (get scores "North" 0) "#0c9379")
     (bar "South" (get scores "South" 0) "#6069bd")
     [:section {:style "border:1px solid #d5dfdd;border-radius:14px;padding:20px;margin:24px 0"}
      [:strong (str "Job 10   /   " (:team job) "   /   " (if (:done job) "Completed" "Open"))]
      [:div {:style "display:flex;gap:9px;flex-wrap:wrap;margin-top:14px"}
       (action "move" "Move to other team" :job/move)
       (action "toggle" (if (:done job) "Reopen" "Complete") :job/toggle)]]
     [:section {:style "background:#f2f6f5;padding:20px;border-radius:14px"}
      [:strong "What changed"]
      [:p (str "Bindings compared before and after the edit — " (:visited result))]
      [:code {:style "display:block;color:#91372b"} (str "Removed   " (pr-str (:removed result)))]
      [:code {:style "display:block;color:#146d59"} (str "Added     " (pr-str (:added result)))]
      [:p "Each edit is checked against a full Datalog query."]]]))
(let [srv (app/serve {:title "Open work by team" :home "/" :principal (fn [_] "demo")
                      :worlds world :routes [["/" page]]
                      :intents {:job/move (fn [& _] (change! :move))
                                :job/toggle (fn [& _] (change! :toggle))}}
                     {:port 0 :ip (tuple 127 0 0 1)})]
  (try
    (if (= "1" (ec.sys/env "DATOM_BROWSER_TEST"))
      (let [[out code] (ec.sys/cmd "node" ["examples/datom-live/dashboard.cjs" (:url srv)])]
        (println out)
        (assert (= code 0)))
      (do (println "Open" (:url srv) "in a browser. Press Ctrl+C to stop.")
          (loop [] (ec.system.process/sleep 60000) (recur))))
    (finally (app/stop! srv) (d/close! conn))))
