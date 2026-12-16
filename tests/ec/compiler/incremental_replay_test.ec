(ns test.ec.compiler.incremental-replay
  (:require [dev.verify.replay :as replay] [logic.lean :as lean]
            [logic.kernel :as kernel] [logic.proof.identity :as identity] [datom :as d]))

(defn check [label expected actual]
  (when-not (= expected actual)
    (throw (ex-info label {:expected expected :actual actual}))))

;; The proof refers to a transparent definition. Change the definition
;; alone, first preserving the proposition, then making the proof invalid.
(def prop [:sort :zero])
(def claim [:pi prop [:pi [:var 0] [:var 1]]])
(def proof [:lambda prop [:lambda [:var 0] [:var 0]]])
(defn export [body]
  (let [rows (:records (lean/propose (lean/empty-graph) ["Claim"] [] prop body))
        decl (assoc (get (last rows) "thm") "safety" "safe" "hints" "abbrev")
        base (lean/decode (lean/encode {:records (conj (vec (butlast rows)) {"def" decl})}))]
    (lean/encode (lean/propose base ["identity"] [] [:const ["Claim"] []] proof))))

(defn counts [result]
  [(:status result) (:checked result) (:restored result) (get-in result [:ledger :written])])

(let [path (str (ec.sys/tmp-dir) "/replay-" (ec.sys/pid) "-" (ec.sys/unique-id))
      file (str path ".ndjson")
      write! (fn [term] (ec.io.files/write file (export term)))
      open-run (fn [conn] (replay/checker conn "kernel-a" {} 30000))]
  (try
    (write! claim)
    (let [conn (replay/open path) run (open-run conn)]
      (try
        (check "index cold" [:checked 2 0 2] (counts (run [file])))
        (check "same generation" [:checked 1 1 0] (counts (run [file])))
        (write! [:app [:lambda prop [:var 0]] claim])
        (check "dependency edit invalidates proof" [:checked 2 0 2] (counts (run [file])))
        (write! [:pi prop [:var 0]])
        (let [failure (run [file])]
          (check "dependency edit invalidates conclusion" [:unverified :conclusion nil]
                 [(:status failure) (:reason failure) (:ledger failure)]))
        (check "no entries from failed export" 4
               (count (d/q '[:find ?k :where [?e :replay/key ?k]] (d/db conn))))
        (finally (d/close! conn))))
    (write! claim)
    (let [conn (replay/open path) run (open-run conn)]
      (try
        (check "reopen revalidates all proofs" [:checked 2 0 0] (counts (run [file])))
        (let [ids (d/q '[:find ?e :where [?e :replay/key ?k]] (d/db conn))]
          (d/transact! conn (mapv (fn [[e]] [:db/add e :replay/content "damaged"]) ids)))
        (let [fresh (open-run conn) after (fresh [file])]
          (check "corruption cannot stand in for checking" [:checked 2 0 2] (counts after))
          (check "repair both current rows" 2 (get-in after [:ledger :repaired]))
          (check "repair persisted" [:checked 1 1 0] (counts (fresh [file]))))
        (doseq [[version policy limit] [["kernel-b" {} 30000] ["kernel-a" kernel/propext 30000]
                                        ["kernel-a" {} 30001]]]
          (check "revision, policy and limit partition the ledger" [:checked 2 0 2]
                 (counts ((replay/checker conn version policy limit) [file]))))
        (finally (d/close! conn))))
    (finally (ec.io.files/rm-rf file) (ec.io.files/rm-rf path))))

(defn snapshot [run paths]
  (let [result (run paths)]
    (check "publish successful replay" :checked (:status result))
    (get-in result [:ledger :snapshot])))

(defn compare-failure [conn before after]
  (try (replay/changes conn before after)
       (catch Exception e (:reason (ex-data e)))))

(let [path (str (ec.sys/tmp-dir) "/snapshot-" (ec.sys/pid) "-" (ec.sys/unique-id))
      file (str path ".ndjson") acc "tests/fixtures/lean/acc.ndjson"
      same {:added #{} :removed #{} :changed #{}}
      names #{["Acc"] ["Acc" "intro"] ["Acc" "rec"]}
      open-run (fn [conn] (replay/checker conn "kernel-a" {} 30000))]
  (try
    (ec.io.files/write file (export claim))
    (let [conn (replay/open path) run (open-run conn)
          first-id (try
                     (let [one (snapshot run [file])
                           both (snapshot run [file acc])]
                       (check "snapshot order and duplicates" both (snapshot run [acc file acc]))
                       (check "add family" (assoc same :added names) (replay/changes conn one both))
                       (check "remove family" (assoc same :removed names) (replay/changes conn both one))
                       one)
                     (finally (d/close! conn)))
          next-conn (replay/open path) next-run (open-run next-conn)]
      (try
        (check "stable after reopening" first-id (snapshot next-run [file]))
        (ec.io.files/write file (export [:app [:lambda prop [:var 0]] claim]))
        (let [changed (snapshot next-run [file])
              other (snapshot (replay/checker next-conn "kernel-b" {} 30000) [file])
              root (d/entity (d/db next-conn) [:replay/document changed])
              page (first (second (ec.data.json/decode (:replay/data root))))
              child (d/entity (d/db next-conn) [:replay/document page])
              delta (assoc same :changed #{["Claim"] ["identity"]})]
          (check "dependency closure" delta (replay/changes next-conn first-id changed))
          (check "different profile" :different-profiles (compare-failure next-conn changed other))
          (check "missing root" :invalid-snapshot (compare-failure next-conn changed "missing"))
          (doseq [row [child root]]
            (d/transact! next-conn [[:db/add (:db/id row) :replay/data "damaged"]])
            (check "damaged snapshot" :invalid-snapshot (compare-failure next-conn first-id changed))
            (check "replay repairs snapshot" changed (snapshot next-run [file]))
            (check "recovered comparison" delta (replay/changes next-conn first-id changed)))
          ;; Simulate termination after writing the pages but before publishing the root.
          (d/transact! next-conn [[:db/retractEntity (:db/id root)]])
          (check "partial publication" :invalid-snapshot (compare-failure next-conn first-id changed))
          (check "prior snapshot survives" same (replay/changes next-conn first-id first-id))
          (let [resumed ((open-run next-conn) [file])]
            (check "fresh checker revalidates" [:checked 2 0 0] (counts resumed))
            (check "recovered root" changed (get-in resumed [:ledger :snapshot]))
            (check "only publish missing root" 1 (get-in resumed [:ledger :documents-written]))
            (check "complete after recovery" delta (replay/changes next-conn first-id changed))))
        (finally (d/close! next-conn))))
    (finally (ec.io.files/rm-rf file) (ec.io.files/rm-rf path))))

;; Independent declarations share the same type and proof. Their names
;; alone distinguish the content keys used for this page boundary test.
(defn identities [n]
  (let [rows (:records (lean/propose (lean/empty-graph) ["A"] [] claim proof))
        t (get (last rows) "thm")]
    (lean/encode
      {:records (into (vec (butlast rows))
                      (mapcat (fn [i]
                                [{"in" i "str" {"pre" 0 "str" (str "test" i)}}
                                 {"thm" (assoc t "all" [i] "name" i)}])
                              (range 4 (+ n 4))))})))

(let [file (str (ec.sys/tmp-dir) "/bulk-" (ec.sys/pid) "-" (ec.sys/unique-id))
      conn (replay/open nil) run (replay/checker conn "bulk" {} 30000)
      measure (fn [n] (ec.io.files/write file (identities n)) (run [file]))]
  (try
    (let [cold (measure 600) edit (measure 601) back (measure 600)
          ledger (fn [r k] (get-in r [:ledger k]))
          a (ledger cold :snapshot) b (ledger edit :snapshot)]
      (check "bulk publication" [:checked 600 0 600] (counts cold))
      (check "four prefix pages and root" 5 (ledger cold :documents-written))
      (check "single new proof" [:checked 1 600 1] (counts edit))
      (check "only one page and root change" 2 (ledger edit :documents-written))
      (check "exact catalog delta" {:added #{["test604"]} :removed #{} :changed #{}}
             (replay/changes conn a b))
      (check "rollback reuses every page" [a 0] [(ledger back :snapshot) (ledger back :documents-written)])
      (check "rollback restores only retained proofs" [:checked 0 600 0] (counts back)))
    (finally (d/close! conn) (ec.io.files/rm-rf file))))

;; Worker scheduling never changes which events or snapshots can be
;; published. The same theorem can be restored once and reused again.
(let [a "tests/fixtures/lean/reverse.ndjson" b "tests/fixtures/lean/diamond.ndjson"
      exercise (fn [width]
                 (let [run (kernel/incremental kernel/propext 30000 width)]
                   (mapv (fn [paths]
                           (let [events (atom [])
                                 result (run paths #(swap! events conj %))]
                             [result @events]))
                         [[a] [a a] [a b] [b] [a b]])))
      serial (exercise 1)]
  (check "incremental workers preserve every event" serial (exercise 4))
  (check "only the previous success can restore a proof"
         [[41 0 0] [62 10 10] [79 10 0] [47 1 0] [88 1 0]]
         (mapv (fn [[r _]] [(:checked r) (:restored r) (:reused r)]) serial))
  (check "invalid width" :worker-count (:reason ((kernel/incremental {} 30000 9) [a]))))

(let [conn (replay/open nil)
      file (str (ec.sys/tmp-dir) "/workers-" (ec.sys/pid) "-" (ec.sys/unique-id))
      run (replay/checker conn "worker-build" {} 30000 4)
      serial (replay/checker conn "worker-build" {} 30000)]
  (try
    (ec.io.files/write file (export claim))
    (let [cold (run [file]) original (get-in cold [:ledger :snapshot])]
      (check "workers publish the same Datom root" original (snapshot serial [file]))
      (check "warm independent of profile scheduling" [:checked 1 1 0] (counts (run [file])))
      (ec.io.files/write file (export [:pi prop [:var 0]]))
      (let [bad (run [file])]
        (check "changed dependency forces admission under the old name"
               [:unverified :conclusion nil] [(:status bad) (:reason bad) (:ledger bad)]))
      (ec.io.files/write file (export claim))
      (check "failure preserves previous successful generation" [:checked 1 1 0] (counts (run [file]))))
    (finally (ec.io.files/rm-rf file) (d/close! conn))))

;; One name has two proofs in different pages. The old proof survives
;; in both snapshots. A shared page must also pass the integrity check.
(let [conn (replay/open nil)
      save! (fn [tag data]
              (let [text (ec.data.json/encode data) id (identity/hash [tag text])]
                (d/transact! conn [{:db/id -1 :replay/document id :replay/data text}])
                id))]
  (try
    (let [name (ec.data.json/encode ["Shared" 1])
          page (save! :page [[name "first"]])
          variant (save! :page [[name "second"]])
          a (save! :snapshot ["same" [page]])
          b (save! :snapshot ["same" [variant page]])
          delta {:changed #{["Shared" 1]} :added #{} :removed #{}}
          row (d/entity (d/db conn) [:replay/document page])]
      (check "variant added" delta (replay/changes conn a b))
      (check "variant removed" delta (replay/changes conn b a))
      (d/transact! conn [[:db/add (:db/id row) :replay/data "damaged"]])
      (check "shared damage" :invalid-snapshot (compare-failure conn a b))
      (check "identical damaged inputs" :invalid-snapshot (compare-failure conn a a)))
    (finally (d/close! conn))))
