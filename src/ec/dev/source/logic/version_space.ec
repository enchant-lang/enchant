(ns ec.dev.source.logic.version-space)

;; A candidate is a truth mask over a small finite domain. Preserve input
;; order for deterministic ties, even when two candidates have equal masks.
(defn certificate
  "Summarize all candidates compatible with the required and forbidden bits.
   The first ID is a witness, not authorization to act on disputed bits."
  [masks domain required forbidden]
  (let [size (count masks)]
    (loop [i 0 witness size survivors 0 may 0 must domain]
      (if (= i size)
        {:first witness :count survivors :may may :must must}
        (let [mask (nth masks i)]
          (if (and (= required (bit-and mask required))
                   (= 0 (bit-and mask forbidden)))
            (recur (inc i) (min witness i) (inc survivors)
                   (bit-or may mask) (bit-and must mask))
            (recur (inc i) witness survivors may must)))))))

(defn restrictions
  "Compile one-vs-rest constraints from active evidence keyed by sample bit."
  [bank head]
  (reduce (fn [[yes no] bit]
            (let [votes (get (:votes bank) bit)
                  positive (contains? votes head)]
              [(if positive (bit-or yes bit) yes)
               (if (> (count votes) (if positive 1 0)) (bit-or no bit) no)]))
          [0 0] (keys (:votes bank))))

(defn classify [certs bit]
  (let [winners (filterv (fn [h] (not= 0 (bit-and bit (:may (get certs h)))))
                         (vec (keys certs)))]
    (cond
      (some (fn [c] (= 0 (:count c))) (vals certs))
      {:decision :abstain :reason :contradiction}
      (and (= 1 (count winners))
           (not= 0 (bit-and bit (:must (get certs (first winners))))))
      {:decision :accept :label (first winners)}
      :else {:decision :abstain :reason :underdetermined})))
