(ns edit-protocol-test
  (:require [ui.edit.protocol :as protocol]
            [ui.edit.document :as d]
            [ui.edit.model :as m]))

(let [before {:blocks [{:id "a" :text "ab"}]}
      after {:blocks [{:id "a" :text "a"} {:id "b" :text "b"}]}]
  (assert (= [{:kind "split" :block "a" :new "b" :at 1}]
             (protocol/difference before after)))
  (assert (= [{:kind "join" :left "a" :right "b" :at 1}]
             (protocol/difference after before))))

(doseq [[doc make attempt fragment] [[d/document d/block d/attempt d/fragment] [m/document m/block m/attempt m/fragment]]]
  (let [original (doc "test" [(make "one" "aβcd")])
        a {:block "one" :offset 1}
        b {:block "one" :offset 3}
        shift (attempt {} original {:op "text/replace" :block "one" :from 1 :to 3 :text "xyz"})]
    (assert (= "βc" (:text (first (fragment original b a)))))
    (assert (= "axyzd" (:text (first (:blocks (:document shift))))))
    (assert (= original (:document (attempt {} (:document shift) (:inverse shift)))))))
