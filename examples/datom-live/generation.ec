(ns example.generation
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.dbsp.grouped :as g] [datom.dbsp.subscription :as sub]
            [datom.dbsp.generation :as route]))

;; Keep a small directory separate from the rotating output stores.
;; The VM fixture cuts power after the old token has been retired.
(def phase (ec.sys/env "DATOM_GENERATION_DEMO"))
(def root (if phase (str (ec.sys/env "RELAY_DIR") "/switch-") (store/fresh-path ".switch")))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))

(defn run! [work]
  (let [src (open "events" a/schema) view (open "view" g/schema)
        directory (open "directory" route/schema)
        stores {"a" (open "a" sub/schema) "b" (open "b" sub/schema)}]
    (try (work src view directory stores)
         (finally (doseq [c [src view directory (get stores "a") (get stores "b")]] (d/close! c))))))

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
                              (ec.io.fs/write (str root "cut") "ready")
                              (ec.runtime.process/sleep 60000))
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
        (run! stage!)
        (println "Reopening after losing the retirement reply.")
        (run! resume!)
        (finally
          (doseq [name ["events" "view" "directory" "a" "b"] ext ["" ".blobs"]]
            (ec.io.fs/rm-rf (str root name ext)))))
  "generation-start" (run! stage!)
  "generation-resume" (run! resume!))
