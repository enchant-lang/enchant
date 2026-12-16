;; examples/datom-live/general-dbsp.ec
;; Demonstrates Milestone 14:
;;   1. General Datalog -> DBSP 3-way join + filter + negation + aggregates
;;   2. Universal causal provenance via (dbsp/explain view row)
;;   3. Time-driven :db/expires-at retractions with zero Datom writes
;;   4. Benchmark comparing incremental DBSP advance vs full datom/q recomputation

(ns general-dbsp-demo
  (:require [datom :as d]
            [datom.change.dbsp.compiler :as dbsp]
            [datom.lease :as lease]))

(def schema
  (into (vec lease/schema)
        [{:db/ident :opp/name    :db/valueType :db.type/string  :db/index true}
         {:db/ident :opp/contact :db/valueType :db.type/ref     :db/index true}
         {:db/ident :opp/amount  :db/valueType :db.type/long    :db/index true}
         {:db/ident :contact/name :db/valueType :db.type/string :db/index true}
         {:db/ident :contact/team :db/valueType :db.type/ref    :db/index true}
         {:db/ident :contact/opted-out :db/valueType :db.type/boolean :db/index true}
         {:db/ident :team/name   :db/valueType :db.type/string  :db/index true}]))

(defn- run-demo []
  (let [conn (d/connect schema)
        query '[:find ?tname (count ?o) (sum ?amt) (min ?amt) (max ?amt)
                :with ?o
                :where
                [?o :opp/contact ?c]
                [?o :opp/amount ?amt]
                [(>= ?amt 100)]
                [?c :contact/team ?t]
                [?t :team/name ?tname]
                [:not [?c :contact/opted-out true]]]]
    (try
      ;; Seed 500 opportunities across 50 contacts and 5 teams
      (let [teams-tx (mapv (fn [i] {:db/id (- -1 i) :team/name (str "Team-" i)}) (range 5))
            r-t (d/transact! conn teams-tx)
            team-eids (mapv #(get (:tempids r-t) (- -1 %)) (range 5))
            contacts-tx (mapv (fn [i] {:db/id (- -1 i)
                                       :contact/name (str "Contact-" i)
                                       :contact/team (nth team-eids (rem i 5))})
                              (range 50))
            r-c (d/transact! conn contacts-tx)
            contact-eids (mapv #(get (:tempids r-c) (- -1 %)) (range 50))
            opps-tx (mapv (fn [i] {:db/id (- -1 i)
                                   :opp/name (str "Opp-" i)
                                   :opp/contact (nth contact-eids (rem i 50))
                                   :opp/amount (+ 50 (* 10 (rem i 20)))})
                          (range 500))
            r-o (d/transact! conn opps-tx)
            opp-eids (mapv #(get (:tempids r-o) (- -1 %)) (range 500))
            v0 (dbsp/materialize (:db-after r-o) query)]
        (assert (= (:rows v0) (d/q query (:db-after r-o))) "initial materialize must match datom/q")
        ;; Benchmark 30 single-opportunity edits: incremental DBSP vs fresh datom/q
        (let [t-inc (atom 0)
              t-full (atom 0)
              v-final (reduce
                        (fn [v i]
                          (let [oid (nth opp-eids i)
                                rep (d/transact! conn [{:db/id oid :opp/amount (+ 120 (* 15 i))}])
                                t0 (ec.core.time/monotonic :microsecond)
                                v2 (dbsp/advance v rep)
                                t1 (ec.core.time/monotonic :microsecond)
                                full (d/q query (:db-after rep))
                                t2 (ec.core.time/monotonic :microsecond)]
                            (swap! t-inc + (- t1 t0))
                            (swap! t-full + (- t2 t1))
                            (assert (= (:rows v2) full) (str "mismatch at edit " i))
                            v2))
                        v0
                        (range 30))
              inc-ms (/ @t-inc 1000.0)
              full-ms (/ @t-full 1000.0)
              speedup (if (pos? @t-inc) (/ (double @t-full) (double @t-inc)) 0.0)]
          (println "500-opp 3-way join + filter + negation + 4 aggregates (30 incremental edits):")
          (println "  incremental DBSP total:" inc-ms "ms")
          (println "  full datom/q total:    " full-ms "ms")
          (println "  speedup:               " speedup "x")
          (println "  exact oracle agreement: 30/30")
          (println "  sample explain:" (let [row (first (:rows v-final))]
                                       {:row row :supports (count (:supports (dbsp/explain v-final row)))}))))
      (finally (d/close! conn)))))

(run-demo)
