(ns datom.coverage-copy-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.routing :as route]
            [datom.replica.audit :as audit] [datom.replica.repair :as repair]
            [datom.replica.apply :as log] [datom.change.dbsp.grouped :as g]
            [datom.change.dbsp.subscription :as sub]))

(def root (store/fresh-path ".carry"))
(def p (a/causal-plan "desk" {:owner :register :status :register}))
(def q (g/plan p "counts" :owner :status))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(defn refusal [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn with-copy [f]
  (let [copy (open "copy" repair/schema)]
    (try (f copy) (finally (d/close! copy)))))

(let [east (open "east" repair/schema) west (open "west" repair/schema)
      fork (open "fork" repair/schema) view (open "view" g/schema) out (open "out" route/schema)
      initial (open "initial" g/schema) output (open "output" sub/schema)
      token (log/handoff! output "feed" 0 nil "east")
      feed (sub/plan q "feed" ["free"])
      first-edit (a/prepare (d/db east) p "job" [["job" :owner :put "Ada"] ["Ada" :status :put "free"]])
      second-edit (a/prepare (d/db west) p "task" [["task" :owner :put "Ada"]])
      serve (repair/serve east p "east" 7)
      via ["east" 7]
      dir (atom {:epoch 1 :nodes [(assoc (route/local east p "east" "a") :repair-source via)]})
      reader (route/client out p "reader" #(deref dir) 1)
      project (fn [_] (g/read! view q ["free"] 0))]
  (try
    (a/accept! east p first-edit)
    (a/accept! west p second-edit)
    (g/advance! east initial q 1 8192 nil)
    (assert (= 1 (sub/advance! output token feed east initial [] nil)))
    (route/track-reads! reader)
    (let [observed (:observation (route/read! reader [])) prior (:through observed)]
      (repair/round! west p (fn [_ _] serve) "east" 7 8 8192)
      ;; Same two events in a different order cannot stand in for West.
      (a/accept! fork p first-edit)
      (a/accept! fork p second-edit)
      (let [db (a/snapshot! west p) cut (a/head db p)
            carry (fn [dst] (repair/carry-coverage! db p cut observed dst))]
        (assert (= :diverged (refusal #(carry fork))))
        (with-copy
          (fn [dst]
            (assert (= :behind (refusal #(carry dst))))
            (audit/compact-copy! db p cut dst)
            (reset! dir {:epoch 2 :nodes [(route/local dst p "new" "c")]})
            (assert (= :unavailable (refusal #(route/read! reader []))))
            (let [basis (d/basis-t (d/db dst))]
              (doseq [bad [(assoc observed :via ["east" 8])
                           (assoc-in observed [:through :prefix] (a/digest ["wrong"]))]]
                (assert (= :unverified-cut (refusal #(repair/carry-coverage! db p cut bad dst)))))
              (assert (= basis (d/basis-t (d/db dst)))))
            (let [sync store/sync!]
              (with-redefs [store/sync! (fn [s] (sync s) (throw (ex-info "lost" {:kind :lost})))]
                (assert (= :lost (refusal #(carry dst))))))
            (disk/checkpoint! (:store dst))))
        (with-copy
          (fn [dst]
            (let [basis (d/basis-t (d/db dst))]
              (assert (zero? (:written (audit/compact-copy! db p cut dst))))
              (assert (carry dst))
              (assert (= basis (d/basis-t (d/db dst)))))
            (assert (= cut (a/head (d/db dst) p)))
            (assert (= :unverified-cut (refusal #(repair/check-receipt! (d/db dst) p "east" 7 prior 2))))
            (assert (= :unverified-cut (refusal #(repair/check-coverage! (d/db dst) p prior cut ["east" 8]))))
            (reset! dir {:epoch 2 :nodes [(route/local dst p "new" "c")]})
            (g/advance! dst view q 1 8192 nil)
            (assert (= :unavailable (refusal #(route/read-view! reader [] project))))
            (assert (= observed (:observation (route/status reader))))
            (assert (= :unverified-cut (refusal #(sub/ready! output token feed dst view [] via))))
            (g/advance! dst view q 1 8192 nil)
            (assert (= {"free" 2} (get-in (route/read-view! reader [] project) [:view :counts])))
            (let [position (sub/ready! output token feed dst view [] via)
                  next-token (log/handoff! output "feed" position token "replacement")
                  first-page (sub/next-change! output feed nil)]
              (assert (= 1 position))
              (assert (= :writer-fenced (refusal #(sub/advance! output token feed east initial [] nil))))
              (assert (= 2 (sub/advance! output next-token feed dst view [] via)))
              (assert (= {"free" 1} (:changes first-page)
                         (:changes (sub/next-change! output feed (:cursor first-page))))))
            ;; Even with a carried proof, the next repair starts at zero.
            (let [seen (atom nil)
                  fetch (fn [req] (reset! seen (second req)) (serve req))
                  result (repair/round! dst p (fn [_ _] fetch) "east" 7 8 8192)]
              (assert (= 0 @seen))
              (assert (= [[]] (:changes result)))
              (assert (= :used-destination (refusal #(audit/compact-copy! db p cut dst))))
              (assert (= cut (a/head (d/db dst) p))))))))
    (finally
      (doseq [c [east west fork view out initial output]] (d/close! c))
      (doseq [name ["east" "west" "fork" "view" "out" "copy" "initial" "output"] suffix ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name suffix))))))
