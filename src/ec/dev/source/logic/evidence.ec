(ns ec.dev.source.logic.evidence
  (:require [ec.data.views :as db]))

;; Each source has at most one active observation per key. Keep the
;; reverse index so withdrawal never depends on a caller-supplied label.
(def empty-bank {:sources {} :votes {}})

(defn withdraw [bank id]
  (if-let [[ks label] (get (:sources bank) id)]
    {:sources (dissoc (:sources bank) id)
     :votes (reduce (fn [votes k]
                      (let [remaining (db/zset-add (get votes k) label -1)]
                        (if (empty? remaining)
                          (dissoc votes k)
                          (assoc votes k remaining))))
                    (:votes bank) ks)}
    bank))

(defn observe
  "Upsert one source. Replaying an ID cannot inflate support."
  [bank id features label]
  (let [ks (vec (distinct features))
        old (get (:sources bank) id)]
    (cond
      (or (nil? id) (nil? label) (empty? ks)) (throw "missing evidence")
      (= old [ks label]) bank
      :else
      (let [base (withdraw bank id)]
        {:sources (assoc (:sources base) id [ks label])
         :votes (reduce (fn [votes k]
                          (assoc votes k (db/zset-add (get votes k {}) label 1)))
                        (:votes base) ks)}))))

(defn explain [bank k minimum]
  (when (or (not (integer? minimum)) (< minimum 1)) (throw "invalid support threshold"))
  (let [votes (get (:votes bank) k {})
        why (cond (empty? votes) :unseen
                  (> (count votes) 1) :contradiction
                  (< (first (vals votes)) minimum) :insufficient
                  :else :unanimous)]
    {:key k :votes votes :reason why
     :decision (if (= why :unanimous) :accept :abstain)
     :label (when (= why :unanimous) (first (keys votes)))}))

(defn consult
  "Try keys in order. A contradiction vetoes that key only."
  [bank features minimum]
  (loop [ks (seq features) trace []]
    (if (empty? ks)
      {:decision :abstain :trace trace}
      (let [result (explain bank (first ks) minimum)]
        (if (= :accept (:decision result))
          (assoc result :trace trace)
          (recur (next ks) (conj trace result)))))))
