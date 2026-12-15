(ns datom.session-chain-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.routing :as r]
            [datom.replica.repair :as repair] [datom.replica.audit :as audit]
            [datom.change.dbsp.grouped :as g] [dev.verify.model :as model]))

(def p (a/causal-plan "desk" {:hours :counter :owner :register :calendar :register}))
(def q (g/plan p "free" :owner :calendar))
(def ordinary (a/plan "desk" (:policies p)))
(def root (store/fresh-path ".chain"))
(defn open [name schema] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(defn clear! [name]
  (doseq [suffix ["" ".blobs"]] (ec.io.files/rm-rf (str root name suffix))))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(def assignments [["job" :owner :put "Ada"]])
(def calendar [["Ada" :calendar :put "free"]])
(def hours [["job" :hours :add 3]])
(defn status! [client pending floor]
  (let [s (r/status client)]
    (assert (= pending (count (:pending s))))
    (assert (= floor (:floor s)))))

;; Check every permutation against a prefix reference. Only the first
;; missing edit may extend the prefix. An older one is a duplicate.
(defn law [events order]
  (let [name (str "case" (apply str order))
        c (open name repair/schema)]
    (try
      (loop [prior 0 todo (concat order [0 1 2])]
        (if (empty? todo)
          (= 3 prior (:value (a/inspect (d/db c) p "job" :hours)))
          (let [i (first todo) op (nth events i)
                outcome (try (if (:duplicate (a/accept! c p op)) :duplicate :ok)
                             (catch e (:kind (ex-data e))))
                n (if (= prior i) (inc prior) prior)]
            (and (= (cond (< i prior) :duplicate (= i prior) :ok :else :missing-parent) outcome)
                 (= n (:high (a/head (d/db c) p)))
                 (= (>= n 3) (some? (a/event (d/db c) (:id (last events)))))
                 (recur n (rest todo))))))
      (finally (d/close! c) (clear! name)))))

(let [east (open "east" repair/schema) west (open "west" repair/schema)
      view (open "view" g/schema) copy (open "copy" repair/schema)
      old (r/local east p "east" "A") fresh (r/local west p "west" "B")
      lost (assoc old :write (fn [e] ((:write old) e) nil))
      members (atom {:epoch 1 :nodes [lost]})
      connect (fn [out] (r/client out p "desk" (fn [] @members) 1))
      base (a/snapshot! east p)]
  (try
    (let [out (open "session" r/schema)
          client (connect out)
          ids (try
                (let [x (r/stage-next! client base "first" assignments)
                      y (r/stage-next! client base "second" calendar)]
                  (assert (= :pending (:status (r/deliver! client))))
                  (status! client 2 [])
                  (assert (= :request-conflict
                             (refused #(r/stage-next! client base "first" calendar))))
                  (assert (= :out-of-order
                             (refused #(r/stage! client (a/prepare base p "independent" hours)))))
                  [x y])
                (finally (d/close! out)))
          again (open "session" r/schema) next (connect again)]
      (try
        (reset! members {:epoch 2 :nodes [old]})
        ;; Retrying with a newer snapshot must reuse the first observations.
        (assert (= (first ids) (r/stage-next! next (a/snapshot! east p) "first" assignments)))
        (assert (= (first ids) (:id (r/deliver! next))))
        (status! next 1 [(first ids)])
        (assert (= (second ids) (:id (r/deliver! next))))
        (let [z (r/stage-next! next (d/db east) "third" hours)]
          (reset! members {:epoch 3 :nodes [fresh]})
          (assert (= :pending (:status (r/deliver! next))))
          (status! next 1 [(second ids)])
          (let [serve (repair/serve east p "east" 1)]
            (assert (= 0 (:pending (repair/round! west p (fn [_ _] serve) "east" 1 2 8192)))))
          (g/advance! west view q 2 8192 nil)
          (assert (= z (:id (r/deliver! next))))
          (status! next 0 [z])
          (let [read (fn [] (r/read-view! next [] (fn [_] (g/read! view q ["free"] 0))))]
            ;; The third edit did not change this result, but the worker
            ;; still owes proof of consuming it before serving the user.
            (assert (= :unavailable (refused read)))
            (g/advance! west view q 1 8192 nil)
            (assert (= {"free" 1} (get-in (read) [:view :counts]))))
          (let [db (a/snapshot! west p [z])
                events (mapv #(a/event db %) (conj ids z))
                target (a/causal-plan "copy" (assoc (:policies p) :flag :register))]
            (assert (= [nil (first ids) (second ids)] (mapv :after events)))
            (assert (= :invalid-envelope (refused #(a/validate! p (dissoc (last events) :after)))))
            (assert (= :invalid-predecessor (refused #(a/validate! ordinary (last events)))))
            (assert (= :schema-mismatch (refused #(a/head db ordinary))))
            (assert (= :incompatible-copy (refused #(audit/replay-copy! db p copy ordinary))))
            (assert (= 3 (:rewritten (audit/replay-copy! db p copy target))))
            (assert (zero? (:rewritten (audit/replay-copy! db p copy target))))
            (assert (= (:sync/id (a/entry (d/db copy) target 2))
                       (:after (:sync/edit (a/entry (d/db copy) target 3)))))
            (let [cases [[0 1 2] [0 2 1] [1 0 2] [1 2 0] [2 0 1] [2 1 0]]
                  proof (model/forall (model/gen-elements cases) #(law events %) {})]
              (assert (= :proven-bounded (:modality proof)))
              (assert (= 6 (:tried proof))))))
        (finally (d/close! again))))
    (finally
      (doseq [c [east west view copy]] (d/close! c))
      (doseq [name ["east" "west" "copy" "view" "session"]] (clear! name)))))

;; Two independent writers can both start their local sequence at 1.
;; Each retry must reuse its own receipt even though the two payloads match.
(let [source (open "ledger" repair/schema) out (open "clients" r/schema)
      node (r/local source p "only" "one")
      client (fn [session] (r/client out p session (fn [] {:epoch 1 :nodes [node]}) 1))
      write! (fn [c]
               (let [id (r/stage-next! c (d/db source) "1" hours)]
                 (assert (= id (:id (r/deliver! c))))
                 (assert (= id (r/stage-next! c (d/db source) "1" hours)))
                 (assert (= :idle (:status (r/deliver! c))))
                 id))]
  (try
    (let [a-id (write! (client "a")) b-id (write! (client "b"))]
      (assert (not= a-id b-id))
      (assert (= 6 (:value (a/inspect (d/db source) p "job" :hours))))
      (assert (= 2 (:high (a/head (d/db source) p)))))
    (finally
      (d/close! source) (d/close! out)
      (clear! "ledger") (clear! "clients"))))
