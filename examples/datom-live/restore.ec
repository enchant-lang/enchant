(ns example.restore
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.audit :as audit]
            [datom.replica.repair :as repair]))

;; A small logical backup of one scope. Only the original edit envelopes
;; travel to a new replica. Routing and peer receipts stay local.
(def p (a/causal-plan "desk" {:hours :counter :team :set}))
(def root (store/fresh-path ".restore"))
(defn with-copy [name f]
  (let [s (disk/open (str root name) {:layout :paged-ranges})
        c (d/connect-with s repair/schema)]
    (try (f c) (finally (d/close! c)))))
(defn add! [c nonce hours team-op]
  (let [edits (cond-> [["job" :hours :add hours]] team-op (conj ["job" :team team-op "Ada"]))]
    (:id (a/accept! c p (a/prepare (d/db c) p nonce edits)))))
(defn verify [c]
  (:rows (audit/compare-cut (a/snapshot! c p) p)))
(defn compact! [c]
  (let [s (:store c) before (verify c)]
    (disk/checkpoint! s)
    (disk/compact-ranges! s)
    (assert (= before (verify c)))))
(defn pull [target source name]
  (let [serve (repair/serve source p name 1)]
    (repair/round! target p (fn [peer epoch] (when (= [peer epoch] [name 1]) serve))
                   name 1 2 8192)))

(try
  ;; Keep the expected cut independently of the copy, then close the backup.
  (let [cut (with-copy "west"
              (fn [west]
                (add! west "start" 1 :insert)
                (let [db (a/snapshot! west p)]
                  (with-copy "backup" #(audit/replay-copy! db p % p))
                  (a/head db p))))]
    (with-copy "west"
      (fn [west]
        (doseq [n (range 1 4)]
          (add! west (str "west-" n) 1 (when (= n 1) :remove))
          (compact! west))
        (println "West after three compactions" (verify west))))
    ;; Restore under a fresh identity and accept an independent edit offline.
    (with-copy "backup"
      (fn [backup]
        (let [db (a/snapshot! backup p)]
          (assert (= cut (a/head db p)))
          (with-copy "east"
            (fn [east]
              (assert (= 1 (:rewritten (audit/replay-copy! db p east p))))
              (assert (= cut (a/head (d/db east) p)))
              (add! east "east" 5 :insert)
              (println "East before repair" (verify east)))))))
    (with-copy "west"
      (fn [west]
        ;; Close East after just one page. The next pull must resume on disk.
        (with-copy "east"
          (fn [east]
            (let [page (pull east west "west")]
              (assert (= 2 (:through page) (:pending page)))
              (println "Repair interrupted with two edits left"))))
        (with-copy "east"
          (fn [east]
            (let [tail (pull east west "west")]
              (assert (= 4 (:through tail)))
              (assert (= 2 (count (:changes tail))))
              (assert (zero? (:pending tail))))
            (dotimes [_ 3] (pull west east "east"))
            ;; West now includes East's own edit. Advance the cursor once
            ;; without applying another contribution to the query.
            (assert (= [[]] (:changes (pull east west "west"))))
            (assert (empty? (:changes (pull east west "west"))))
            (assert (= (verify west) (verify east) #{["job" :hours 9] ["job" :team ["Ada"]]}))
            (compact! east)))))
    (with-copy "east"
      (fn [east]
        (assert (= 5 (:high (a/head (d/db east) p))))
        (let [rows (verify east)]
          (assert (= #{["job" :hours 9] ["job" :team ["Ada"]]} rows))
          (println "Reopened after convergence" rows)))))
  (finally
    (doseq [name ["west" "east" "backup"] ext ["" ".blobs"]]
      (ec.io.files/rm-rf (str root name ext)))))
