(ns example.takeover
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as repair]
            [datom.replica.apply :as log] [datom.change.dbsp.grouped :as g]
            [datom.change.dbsp.subscription :as sub]))

;; Keep both publishers alive through a handoff. The trusted host
;; requires the same mirror for every confirmation in the old term.
;; Here all disks are local and mirror replies are direct calls.
(def root (store/fresh-path ".takeover"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def p (a/causal-plan "schedule" {:owner :register :status :register}))
(def q (g/plan p "by-status" :owner :status))
(def feed (sub/plan q "dashboard" ["free" "busy"]))
(defn edit! [src view id ops]
  (a/accept! src p (a/prepare (d/db src) p id ops))
  (g/advance! src view q 8 16384 nil))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))

(let [east (open "east" repair/schema) west (open "west" repair/schema)
      ev (open "ev" g/schema) wv (open "wv" g/schema)
      old (open "old" sub/schema) mirror (open "mirror" sub/schema)
      spare (open "spare" sub/schema)
      writer (log/handoff! old "dashboard" 0 nil "east")
      importer (log/handoff! mirror "dashboard" 0 nil "west-copy")
      standby (log/handoff! spare "dashboard" 0 nil "north-copy")
      publish! (fn [] (sub/advance! old writer feed east ev [] nil))
      receive! (fn [] (sub/accept-page! mirror importer feed (sub/page! old feed 0 8)))
      handler (repair/serve east p "east" 1)
      prepare! (fn [] (sub/ready! mirror importer feed west wv [] ["east" 1]))]
  (try
    (edit! east ev "morning" [["visit" :owner :put "Ada"] ["Ada" :status :put "free"]])
    (edit! west wv "afternoon" [["call" :owner :put "Sam"] ["Sam" :status :put "busy"]])
    (publish!)
    (receive!)
    (let [delayed (sub/mirror-cursor! mirror importer feed)
          first-row (sub/confirmed-change! old feed nil delayed)
          cursor (:cursor first-row)]
      (assert (= {"free" 1} (:changes first-row)))
      (assert (= :unverified-cut (refused prepare!)))
      (println "West has its own appointment. Fetching the missing visit before takeover.")
      (repair/round! west p (fn [_ _] handler) "east" 1 8 16384)
      (g/advance! west wv q 8 16384 nil)
      (let [position (prepare!)
            promote! (fn [] (log/handoff! mirror "dashboard" position importer "west"))
            promoted (promote!)]
        (assert (= promoted (promote!)))
        ;; A partitioned old writer can still compute its own output 2.
        (edit! east ev "change" [["Ada" :status :put "busy"]])
        (assert (= 2 (publish!)))
        (assert (= :writer-fenced (refused receive!)))
        (assert (= :writer-fenced (refused #(sub/mirror-cursor! mirror importer feed))))
        (assert (nil? (sub/confirmed-change! old feed cursor delayed)))
        (println "East can compute, but its old acknowledgement ends at output 1.")
        (sub/advance! mirror promoted feed west wv [] ["east" 1])
        (let [copy! (fn [] (sub/accept-page! spare standby feed (sub/page! mirror feed 0 8)))
              ack (copy!)
              next-row (sub/confirmed-change! mirror feed cursor ack)]
          (assert (= {"busy" 1} (:changes next-row)))
          (assert (= :diverged (refused #(sub/confirmed-change! old feed cursor ack))))
          (println "West confirms its own output 2 on a fresh mirror." (:changes next-row))
          ;; Keep the independent edit. Repair input facts instead of
          ;; merging conflicting samples from the two output histories.
          (repair/round! west p (fn [_ _] handler) "east" 1 8 16384)
          (g/advance! west wv q 8 16384 nil)
          (assert (= 3 (sub/advance! mirror promoted feed west wv [] nil)))
          (let [last-row (sub/confirmed-change! mirror feed (:cursor next-row) (copy!))
                counts (merge-with + (:changes first-row) (:changes next-row) (:changes last-row))]
            (assert (= {"free" 0 "busy" 2} counts))
            (assert (= last-row (sub/next-change! spare feed (:cursor next-row))))
            (println "The late edit reached West. Final counts" counts)))))
    (finally
      (doseq [c [east west ev wv old mirror spare]] (d/close! c))
      (doseq [name ["east" "west" "ev" "wv" "old" "mirror" "spare"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))
