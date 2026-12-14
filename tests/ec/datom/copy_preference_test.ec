(ns datom.copy-preference-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as repair]
            [datom.replica.routing :as route] [dev.verify.model :as model]))

(def root (store/fresh-path ".preference"))
(def p (a/plan "desk" {:hours :counter}))
(defn open [id] (d/connect-with (disk/open (str root "/" id) {:layout :paged-ranges}) route/schema))

(let [source (open "home") east (open "east") spare (open "spare") out (open "out")
      home (assoc (route/local source p "home" "one") :repair-source ["home" 1])
      pages (repair/serve source p "home" 1)
      calls (atom []) live (atom #{}) epoch (atom 1)
      peer (fn [db name]
             (let [handler (repair/serve-restoring db p ["home" 1] [name 1] (fn [_ _] pages) 1 16384)]
               (route/remote-copy name name 1
                 (fn [request]
                   (swap! calls conj name)
                   (when (contains? @live name) (handler request))))))
      nodes [home (peer east "east") (peer spare "spare")]
      client (fn [n] (route/client out p "desk" (fn [] {:epoch @epoch :nodes nodes}) n))
      two (client 2)
      check (fn [c available]
              (reset! calls [])
              (reset! live available)
              (try (:copies (route/confirm-through! c "home" 1 (a/snapshot! source p)))
                   (catch e (:kind (ex-data e)))))
      edit (fn [nonce] (a/accept! source p (a/prepare (d/db source) p nonce [["job" :hours :add 1]])))]
  (try
    (edit "first")
    (edit "second")
    (assert (= :insufficient-copies (check two #{"spare"})))
    (assert (= ["east" "spare"] @calls))
    ;; The pending reply changes only the next order. A fresh call must succeed.
    (assert (= 2 (check two #{"spare"})))
    (assert (= ["spare"] @calls))
    (edit "third")
    (assert (= :insufficient-copies (check two #{})))
    (assert (= ["spare" "east"] @calls))
    (assert (= 2 (check two #{"spare"})))
    ;; A directory change resets the preference even with identical names.
    (swap! epoch inc)
    (assert (= 2 (check two #{"east" "spare"})))
    (assert (= ["east" "spare"] @calls))
    ;; A confirmed member goes first, then a repairing peer if required.
    (assert (= :insufficient-copies (check two #{"east"})))
    (assert (= ["spare" "east"] @calls))
    (assert (= 2 (check two #{"east"})))
    (assert (= ["east"] @calls))
    ;; Both peers now hold every edit. Test every transition between
    ;; availability sets, with one and two required remote domains.
    (let [sets [#{} #{"east"} #{"spare"} #{"east" "spare"}]
          cases (vec (for [before sets after sets n [2 3]] [before after n]))
          law (fn [[before after n]]
                (let [c (client n)
                      _ (check c before)
                      result (check c after)]
                  (and (= result (if (>= (inc (count after)) n) n :insufficient-copies))
                       (= (count @calls) (count (distinct @calls)))
                       (if (= result n)
                         (= (dec n) (count (filter #(contains? after %) @calls)))
                         (= #{"east" "spare"} (set @calls))))))
          proof (model/forall (model/gen-elements cases) law {})]
      (assert (= [:proven-bounded 32] [(:modality proof) (:tried proof)])))
    (finally
      (doseq [db [source east spare out]] (d/close! db))
      (ec.io.files/rm-rf root))))
