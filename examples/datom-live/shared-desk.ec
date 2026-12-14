(ns examples.datom-live.shared-desk
  "Two writable copies of the same jobs and slots. Count each visible fact once."
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as repair]
            [datom.replica.apply :as log] [datom.replica.ballot :as ballot]
            [datom.replica.routing :as route]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.publication :as pub]))

(def policy (a/causal-plan "dispatch" {:job :register :slot :register}))
(def query (g/product-plan policy "matching" :job :slot))
(def labels ["North" "South" "Remote"])
(def feed (sub/plan query "availability" labels))
(def phase (ec.sys/env "DATOM_SHARED_PHASE"))
(def root (if phase (str (ec.sys/env "RELAY_DIR") "/shared") (store/fresh-path ".shared-desk")))
(defn open [id schema] (d/connect-with (disk/open (str root "/" id) {:layout :paged-ranges}) schema))
(defn edit! [db nonce ops]
  (:id (a/accept! db policy (a/prepare (d/db db) policy nonce ops))))
(defn pull! [target source name]
  (let [serve (repair/serve source policy name 1)]
    (loop []
      (when (pos? (:pending (repair/round! target policy (fn [_ _] serve) name 1 2 32768)))
        (recur)))))
(defn refresh! [source view floor size]
  (loop []
    (if (pos? (:pending (g/advance! source view query size 32768 nil)))
      (recur)
      (:counts (g/read-after! source view query labels floor)))))

(defn start! [db] (edit! db "start" [["j1" :job :put "North"] ["j2" :job :put "North"] ["j3" :job :put "South"]
                         ["s1" :slot :put "North"] ["s2" :slot :put "North"] ["s3" :slot :put "South"]]))
(defn left! [db] (edit! db "left" [["j1" :job :put "South"] ["s4" :slot :put "North"]]))
(defn right! [db] (edit! db "right" [["j1" :job :put "Remote"] ["j4" :job :put "North"]]))
(defn decision! [db] (edit! db "decision" [["j1" :job :put "South"] ["s2" :slot :put "South"]]))

;; Start with East, then the spare. Count only placement requests.
(defn placement [west routes east-fetch spare-fetch attempts]
  (let [home (assoc (route/local west policy "west" "west") :repair-source ["west" 1])
        member (fn [id fetch]
                 (route/remote-copy id id 1
                   (fn [query] (swap! attempts conj id) (fetch query))))
        east (member "east" east-fetch)
        spare (member "spare" spare-fetch)]
    (route/client routes policy "availability" (fn [] {:epoch 1 :nodes [home east spare]}) 2)))

(defn check-placement! [attempts]
  (assert (= ["east" "spare" "spare" "spare"] @attempts))
  (println "Backup requests across three publication attempts" @attempts))

(when-not phase
 (let [east (open "east" repair/schema) west (open "west" repair/schema)
      spare (open "spare" repair/schema) routes (open "routes" route/schema)
      pages (repair/serve west policy "west" 1)
      backup (repair/serve-restoring spare policy ["west" 1] ["spare" 1] (fn [_ _] pages) 2 32768)
      attempts (atom [])
      client (placement west routes (fn [_] nil) backup attempts)
      x (open "x" g/schema) y (open "y" g/schema)
      from (open "from" sub/schema) to (open "to" sub/schema)
      blue (log/handoff! from "availability" 0 nil "east")
      green (log/handoff! to "availability" 0 nil "west")
      names ["a" "b" "c"] group (ballot/window-group "results" names 4)
      voters (mapv #(open % ballot/schema) names)
      [a1 b c] (mapv ballot/local voters names)
      old (ballot/directory group [a1 b]) next (ballot/directory group [b c])
      poll (pub/state-reader old feed)]
  (try
    (doseq [i (range 3)] (ballot/enroll! (nth voters i) group (nth names i)))
    (start! east)
    (pull! west east "east")
    (let [first-view (refresh! east x [] 1)]
      (assert (= first-view (refresh! west y [] 4) {"North" 4 "South" 1 "Remote" 0}))
      (println "Both offices hold the same records. Four North matches and one South."))
    ;; Independent edits to j1 are concurrent. The new slot and job are unrelated.
    (let [left (left! east)
          right (right! west)
          floor [left right]]
      (refresh! east x [left] 1)
      (let [confirm (repair/serve-coverage west policy ["east" 1] ["west" 1])
            publish (fn [fetch] (pub/publish-covered! old feed from blue east x [left] nil
                                                       ["east" 1] ["west" 1] fetch))]
        ;; Equal log lengths do not imply equal histories.
        (assert (= :unverified-cut (try (publish confirm) (catch e (:kind (ex-data e))))))
        (assert (= :unconfirmed (try (publish (fn [_] "")) (catch e (:kind (ex-data e))))))
        (assert (nil? (ballot/latest! old (:stream feed) nil)))
        (pull! west east "east")
        (publish confirm)
        (assert (= {"North" 3 "South" 2 "Remote" 0} (:counts (poll old))))
        ;; A reader cannot complete an incomplete pair on West's behalf.
        (assert (= :unconfirmed (try (poll next) (catch e (:kind (ex-data e)))))))
      (pull! east west "west")
      (let [merged (refresh! west y floor 4)]
        (assert (= merged (refresh! east x floor 1) {"North" 6 "South" 1 "Remote" 0}))
        (assert (= :conflict (:status (a/inspect (d/db west) policy "j1" :job))))
        (println "Both edits reached both replicas. The disputed job contributes nowhere." merged))
      ;; West has a different edit order. Prove coverage before taking over.
      (pub/follow! next feed to green 4)
      (assert (= 1 (get-in (poll next) [:cursor :position])))
      (let [attempt #(pub/publish-placed! next feed to green west y floor ["east" 1] ["west" 1] client)]
        (assert (= :insufficient-copies (try (attempt) (catch e (:kind (ex-data e))))))
        (assert (= 1 (:revision (ballot/latest! next (:stream feed) nil))))
        (attempt)
        (assert (= {"North" 6 "South" 1 "Remote" 0} (:counts (poll next))))
        (println "East stopped answering. West published after the spare caught up."))
      ;; After review, assign j1 and a slot together in one change.
      (let [decision (decision! west)
            settled (refresh! west y [decision] 1)]
        (pub/publish-placed! next feed to green west y [decision] nil ["west" 1] client)
        (check-placement! attempts)
        (pull! east west "west")
        (assert (:duplicate (a/accept! east policy (a/event (d/db west) decision))))
        (pub/follow! old feed from blue 4)
        ;; East's return reaccepted the same value on a different pair.
        ;; Offer all three routes so the reader can find matching votes.
        (assert (= settled (refresh! east x [decision] 1)
                   (:counts (poll (ballot/directory group [b c a1])))
                   (:counts (pub/materialize! old feed from blue nil 4 :auto))
                   {"North" 4 "South" 4 "Remote" 0}))
        (println "One resolution, two delivery attempts. Both offices and the chosen result agree." settled)))
    (finally
      (doseq [db (into voters [east west spare routes x y from to])] (d/close! db))
      (ec.io.files/rm-rf root)))))
