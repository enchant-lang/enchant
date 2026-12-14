(ns datom.repair-pages-test
  (:require [datom.replica.repair :as r] [datom.replica.attributes :as a]
            [ec.runtime.cluster :as wire]))

;; Compare the server to a direct encoding of each admissible prefix.
;; Isolate page selection from disk and from application of edits.
(let [p (a/plan "desk" {:note :register})
      key (r/endpoint p "source" 1)
      entries (mapv (fn [i]
                      {:sync/prefix (a/digest [i])
                       :sync/edit {:nonce (str i) :id (a/digest ["edit" i])
                                   :version (:version p)
                                   :ops [["job" :note :put (apply str (repeat (mod (* 37 i) 503) "x")) []]]}})
                    (range 68))
      reads (atom [])
      frame (fn [start n]
              (wire/encode-wire
                [key start (:sync/prefix (nth entries start)) 67
                 (mapv :sync/edit (subvec entries (inc start) (+ start 1 n)))
                 (:sync/prefix (nth entries (+ start n)))]))]
  (with-redefs [a/snapshot! (fn [_ _] nil)
                a/head (fn [_ _] {:high 67})
                a/entry (fn [_ _ i] (swap! reads conj i) (nth entries i))]
    (let [serve (r/serve nil p "source" 1)
          ask (fn [start limit budget]
                (reset! reads [])
                (let [reply (serve [key start (:sync/prefix (nth entries start)) limit budget])]
                  (assert (= @reads (vec (distinct @reads))))
                  reply))]
      (doseq [n (range 1 65)]
        (let [expected (frame 3 n)
              exact (ec.data.bytes/size expected)]
          (assert (= expected (ask 3 64 exact)))
          (when (> n 1)
            (assert (= (frame 3 (dec n)) (ask 3 64 (dec exact)))))))
      (assert (= (frame 3 11) (ask 3 11 1048576)))
      (assert (= (frame 65 2) (ask 65 64 1048576)))
      (assert (= (frame 67 0) (ask 67 64 1048576)))
      (assert (try (ask 3 64 512) false (catch e (= :budget-too-small (:kind (ex-data e)))))))))
