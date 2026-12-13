(ns durable.partition
  (:require [datom.dbsp.totals :as t] [ec.runtime.cluster :as wire]))
(def dir (ec.sys/env "JOBS"))
(defn path [key] (str dir "/" key))
(defn save [key data] (ec.io.fs/write (path key) (wire/encode-wire data)))
(defn load-frame [key] (wire/decode-wire (ec.io.fs/read (path key))))
(defn plan [n]
  (t/split (t/start ["red" "blue"])
           {:query :demo :basis 4 :added [[1 "red" 1] [2 "blue" 3] [3 "red" 6] [4 "blue" 9]]}
           n))
(case (ec.sys/env "ROLE")
  "source" (doseq [job (:jobs (plan 3))] (save (str "input-" (:id job)) job))
  "worker" (let [id (ec.sys/env "SLOT") result (t/work (load-frame (str "input-" id)))]
             (when (= "yes" (ec.sys/env "INTERRUPT"))
               (save "ready" true)
               (ec.runtime.process/sleep 60000))
             (save (str "output-" id) result))
  "merge" (let [p (plan 3) replies (mapv #(load-frame (str "output-" %)) [2 2 0 1])
                merged (t/finish p replies)]
            (assert (= {"red" 7 "blue" 12} (t/values merged)))
            (assert (= (t/values merged) (t/values (t/execute (plan 2) :cpu))))
            (doseq [bad [(take 3 replies) (conj replies (assoc (first replies) :sums {}))
                         (conj replies (assoc (first replies) :token "another"))]]
              (assert (try (t/finish p bad) false (catch e (= :invalid-totals (:reason (ex-data e)))))))))
