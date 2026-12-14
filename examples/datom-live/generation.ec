(ns example.generation
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.generation :as route] [datom.replica.ballot :as ballot]))

;; Three directory voters. Start with west and central, recover with
;; central and east. The local demo uses three stores on one host.
;; The VM fixture cuts power after the old token has been retired.
(def phase (ec.sys/env "DATOM_GENERATION_DEMO"))
(def root (if phase (str (ec.sys/env "RELAY_DIR") "/switch-") (store/fresh-path ".switch")))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))

(def voters (ballot/group "schedule" ["west" "central" "east"]))

(defn remote-voter! [member]
  (let [v (open member ballot/schema)
        [status listener] (ec.io.net/listen-unix (str root "out.sock") :line)]
    (assert (= :ok status))
    (ballot/enroll! v voters member)
    (ec.io.files/write (str root "id") (ballot/endpoint voters member "counts"))
    (loop [] (ballot/serve! v voters member "counts" listener) (recur))))

(defn run! [member work]
  (let [src (open "events" a/schema) view (open "view" g/schema)
        local (when (or (nil? phase) (= member "west")) (open member ballot/schema))
        central (when-not phase (open "central" ballot/schema))
        stores {"a" (open "a" sub/schema) "b" (open "b" sub/schema)}]
    (try
      (when (and (= member "west") (not= phase "generation-check"))
        (ballot/enroll! local voters "west")
        (when central
          (ballot/enroll! central voters "central")
          (let [east (open "east" ballot/schema)]
            (try (ballot/enroll! east voters "east") (finally (d/close! east))))))
      (let [one (if local (ballot/local local member)
                    (ballot/remote voters member "counts" (str root "east.sock")))
            other (if central (ballot/local central "central")
                      (ballot/remote voters "central" "counts" (str root "central.sock")))
            directory (ballot/directory voters [one other])]
        (assert (= :no-quorum
                   (try (route/status! (ballot/directory voters [one]) feed)
                        (catch e (:kind (ex-data e))))))
        (println member "alone refused. Joining central.")
        (work src view directory stores))
      (finally
        (when central (d/close! central))
        (when local (d/close! local))
        (doseq [c [src view (get stores "a") (get stores "b")]] (d/close! c))))))

(defn stage! [src view directory stores]
  (let [old (get stores "a") fresh (get stores "b")
        writer (log/handoff! old "counts" 0 nil "blue")
        shadow (log/handoff! fresh "counts" 0 nil "green")
        edit! (fn [id ops]
                (a/accept! src policy (a/prepare (d/db src) policy id ops))
                (g/advance! src view query 8 16384 nil))]
    (sub/seed! old writer feed nil nil 1)
    (let [start (route/start! directory feed "a" old writer)]
      (edit! "first" [["visit" :owner :put "Ada"] ["Ada" :status :put "free"]])
      (sub/advance! old writer feed src view [] nil)
      (sub/seed! fresh shadow feed nil nil 2)
      (sub/accept-page! fresh shadow feed (sub/page! old feed 0 1))
      (edit! "second" [["Ada" :status :put "busy"]])
      (route/prepare! directory feed start stores "b" shadow src view [] nil)
      (println "Prepared B at output 1. A calendar update is waiting.")
      ;; Lose the reply to the second fence change. The directory
      ;; still says pending. No new publisher was returned to a caller.
      (let [handoff log/handoff!]
        (with-redefs [log/handoff!
                      (fn [out stream n previous owner]
                        (let [result (handoff out stream n previous owner)]
                          (when (= previous writer)
                            (when phase
                              (ec.io.files/write (str root "cut") "ready")
                              (ec.system.process/sleep 60000))
                            (throw (ex-info "Lost retirement reply" {:kind :interrupted})))
                          result))]
          (assert (= :interrupted
                     (try (route/recover! directory feed stores) (catch e (:kind (ex-data e)))))))))))

(defn resume! [src view directory stores]
  (let [pending (route/status! directory feed)
        old-token (get-in pending [:active :token])
        cursor (get-in pending [:pending :cut])
        _ (assert (= 1 (:position cursor)))
        decision (route/recover! directory feed stores)
        {:keys [name token]} (:active decision)
        out (get stores name)]
    (assert (= "b" name))
    (assert (= decision (route/recover! directory feed stores)))
    (assert (= :writer-fenced
               (try (sub/advance! (get stores "a") old-token feed src view [] nil)
                    (catch e (:kind (ex-data e))))))
    (assert (= 2 (sub/advance! out token feed src view [] nil)))
    (let [row (sub/next-change! out feed cursor)]
      (assert (= {"free" -1 "busy" 1} (:changes row)))
      (println "Recovered B. A is fenced. Output 2" (:changes row)))))

(case phase
  nil (try
        (run! "west" stage!)
        (println "Reopening after losing the retirement reply.")
        (run! "east" resume!)
        (finally
          (doseq [name ["events" "view" "west" "central" "east" "a" "b"] ext ["" ".blobs"]]
            (ec.io.files/rm-rf (str root name ext)))))
  "generation-central" (remote-voter! "central")
  "generation-east" (remote-voter! "east")
  "generation-check"
  (run! "west"
    (fn [_ _ directory stores]
      (let [decision (route/recover! directory feed stores)]
        (assert (= 3 (:revision decision)))
        (assert (= "b" (get-in decision [:active :name])))
        (assert (= 2 (log/position (d/db (get stores "b")) "counts"))))))
  "generation-start" (run! "west" stage!)
  "generation-resume" (run! "east" resume!))
