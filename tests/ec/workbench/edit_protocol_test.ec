(ns edit-protocol-test (:require [live.edit.protocol :as protocol]))

(let [before {:blocks [{:id "a" :text "ab"}]}
      after {:blocks [{:id "a" :text "a"} {:id "b" :text "b"}]}]
  (assert (= [{:kind "split" :block "a" :new "b" :at 1}]
             (protocol/difference before after)))
  (assert (= [{:kind "join" :left "a" :right "b" :at 1}]
             (protocol/difference after before))))
