(ns datom.repair-test
  (:require [datom :as d] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [ec.runtime.cluster :as wire]))
(def p (a/plan "desk" {:hours :counter}))
(def root (str (ec.sys/tmp-dir) "/verify-repair-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [suffix] (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) r/schema))
(defn refused? [kind f] (try (f) false (catch e (= kind (:kind (ex-data e))))))
(let [x (open "x") y (open "y") handler (r/serve x p "x" 1)
      allowed (atom nil) resolve (fn [_ _] @allowed)
      fetch (fn [] (r/round! y p resolve "x" 1 2 4096))]
  (try
    (doseq [i (range 3)]
      (a/accept! x p (a/prepare (d/db x) p (str i) [["x" :hours :add 1]])))
    (reset! allowed (fn [req] (reset! allowed nil) (handler req)))
    (assert (refused? :revoked fetch))
    (reset! allowed (fn [req] (wire/encode-wire (assoc (wire/decode-wire (handler req)) 5 "bad"))))
    (assert (refused? :bad-page fetch))
    (reset! allowed handler)
    (assert (refused? :budget-too-small #(r/round! y p resolve "x" 1 1 512)))
    (assert (refused? :bad-request #(r/round! y p resolve "x" 2 1 4096)))
    (assert (= 0 (:high (a/head (d/db y) p))))
    (assert (= 1 (:pending (fetch))))
    (assert (= 0 (:pending (fetch))))
    (assert (empty? (:changes (fetch))))
    (assert (= 3 (:value (a/inspect (d/db y) p "x" :hours))))
    (finally
      (d/close! x) (d/close! y)
      (doseq [suffix ["x" "y" "x.blobs" "y.blobs"]] (ec.io.fs/rm-rf (str root suffix))))))
