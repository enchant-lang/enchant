(ns datom.edit-delivery-test
  (:require [datom.replica.exchange :as x] [datom.replica.attributes :as a]
            [ec.runtime.cluster :as wire] [ec.dev.check.verify.model :as model]))

(def p (a/causal-plan "desk" {:note :register}))
(def first-edit (a/envelope p "start" [["job" :note :put "one" []]] nil))
(defn change [n]
  (a/envelope p "next" [["job" :note :put (apply str (repeat n "xy")) [(:id first-edit)]]]
              (:id first-edit)))
(def key (x/edit-endpoint p "west" 1))
(def wrong-epoch (x/edit-endpoint p "west" 2))
(def wrong-node (x/edit-endpoint p "east" 1))
(def other (a/plan "desk" {:note :register}))
(def wrong-policy (x/edit-endpoint other "west" 1))
(defn refused? [f] (try (f) false (catch _ true)))

;; The prefix and the inner destination must agree independently.
(let [e (change 12) frame (x/edit-frame key e)
      raw (fn [endpoint id ops after]
            (str key "/!" (wire/encode-wire [endpoint id (:nonce e) ops after])))]
  (assert (= e (x/parse-edit p key frame)))
  (doseq [wrong [wrong-epoch wrong-node wrong-policy]]
    (assert (not= (x/receipt key (:id e)) (x/receipt wrong (:id e))))
    (assert (refused? #(x/parse-edit p wrong frame)))
    (assert (refused? #(x/parse-edit p key (raw wrong (:id e) (:ops e) (:after e))))))
  (doseq [bad [(raw key (:id first-edit) (:ops e) (:after e))
               (raw key (:id e) (:ops e) nil)
               (raw key (:id e) (:ops first-edit) (:after e))
               (str frame "x") (str key "/!" (wire/encode-wire []))]]
    (assert (refused? #(x/parse-edit p key bad)))))

(let [wide (a/envelope p "wide" [["job" :note :put (apply str (repeat 1024 (apply str (repeat 96 "x")))) []]] nil)
      cases [first-edit (change 0) (change 1) (change 65) wide]
      roundtrip (fn [e] (let [frame (x/edit-frame key e)]
                          (and (= e (x/parse-edit p key frame))
                               (<= (count (x/receipt key (:id e))) 512))))
      result (model/forall (model/gen-elements cases) roundtrip {})]
  (assert (= :proven-bounded (:modality result)))
  (assert (= 5 (:tried result))))
