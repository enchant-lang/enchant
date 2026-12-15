(ns example.repair
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.repair :as r] [datom.replica.attributes :as a]))
(def p (a/plan "desk" {:hours :counter}))
(def root (str (ec.sys/tmp-dir) "/repair-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(def members [["A" 1] ["B" 1] ["C" 1]])
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) r/schema))
(def stores (mapv #(open (first %)) members))
(def sources (mapv (fn [c [name epoch]] (r/serve c p name epoch)) stores members))
(def available (atom {}))
(defn resolve-peer [name epoch] (get @available [name epoch]))
(defn start [idx]
  (r/service (nth stores idx) p (fn [] (remove #{(nth members idx)} members))
             resolve-peer 1 4096))
(defn values [] (mapv #(get (a/inspect (a/snapshot! % p) p "job" :hours) :value) stores))
(try
  (doseq [idx (range 3)]
    (let [c (nth stores idx)]
      (a/accept! c p (a/prepare (d/db c) p (str "request-" idx) [["job" :hours :add (inc idx)]]))))
  (let [services (mapv start (range 3))]
    (println "During partition" (values))
    (assert (= [1 2 3] (values)))
    (doseq [tick services] (assert (every? #(= :retry (:status %)) (tick 0))))
    (reset! available (zipmap members sources))
    (doseq [tick services] (tick 100))
    ;; Forget every in-memory cursor and retry state. Only the stores survive.
    (let [restarted (mapv start (range 3))]
      (doseq [n (range 4) tick restarted] (tick (+ 200 n)))
      (let [sample (r/progress nil ((first restarted) 290))
            again (r/progress sample ((first restarted) 291))]
        (assert (:caught-up sample))
        (assert (empty? (:delta again)))
        (println "Stable sampled peer progress" (:rows again)))
      (println "Reconnected" (values))
      (assert (= [6 6 6] (values)))
      (assert (every? #(and (= :ok (:status %)) (zero? (:pending %))
                            (empty? (:changes %))) ((first restarted) 300)))))
  (finally
    (doseq [c stores] (d/close! c))
    (doseq [[name _] members ext ["" ".blobs"]] (ec.io.files/rm-rf (str root name ext)))))
