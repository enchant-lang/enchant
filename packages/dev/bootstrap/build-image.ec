;; One verified unit stream feeds SDK ownership and precompiled metadata.
;; Workers own disjoint files in a disposable image; one caller seals metadata.
(ns build-image (:require [build :as build] [build-execution :as execution]
                          [build-plan :as plan]))

(defn- write-term! [destination value]
  (let [temporary (str destination ".writing-" (System/unique_integer (list :positive)))]
    (try
      (File/write! temporary (ec.data.bytes/term-encode value (list :deterministic)))
      (File/rename! temporary destination)
      (finally (File/rm temporary)))))

(defn assemble!
  "Copy, relocate and authenticate small batches of complete units.
   Amortize Task handoff and native proof framing across at most sixteen units.
   complete includes existing floor units; manifest identifies units to copy.
   The native writer validates each complete unit from actual source and BEAM
   bytes. Merge only disjoint ownership; publish metadata after all succeed."
  [manifest complete root outputs ebin inventory-path index-path jobs]
  (let [scratch (str inventory-path ".units-" (System/unique_integer (list :positive)))
        _ (reduce (fn [owners [source record]]
                    (reduce (fn [out module]
                              (when (contains? out module)
                                (throw (ex-info "Duplicate image module ownership" {:module module})))
                              (assoc out module source)) owners (:modules record))) {} complete)]
    (File/mkdir_p! scratch)
    (try
      (let [modules
            (execution/reduce! (min 4 jobs)
              (fn [batch]
                (let [unit (:unit batch) copied (:copied batch)
                      proof (Path/join scratch (str (System/unique_integer (list :positive)) ".term"))]
                  (when (seq copied)
                    (build/assemble-outputs! copied outputs ebin)
                    (build/relocate-unit-sources! copied root ebin))
                  (BeamLisp.AOT/write_sdk_inventory! root unit ebin proof)
                  ;; This decoder and native writer are the existing SDK proof
                  ;; boundary; no copied receipt is allowed to bless new bytes.
                  (let [rows (BeamLisp.AOT/decode_sdk_inventory! (File/read! proof))]
                    (File/rm! proof)
                    rows)))
              (fn [out _ rows]
                (reduce (fn [acc [module row]]
                          (when (contains? acc module)
                            (throw (ex-info "Duplicate image inventory identity" {:module module})))
                          (assoc acc module row)) out rows))
              {} (map (fn [batch]
                        {:unit (into {} batch)
                         :copied (into {} (filter (fn [[source _]] (contains? manifest source)) batch))})
                      (Enum/chunk_every (to-list (sort-by first complete)) 16)))
            entries
            ;; This is an eager seal over already verified data. A lazy map
            ;; per unit captures the entire module inventory and repeatedly
            ;; constructs/forces dependency-tracked sequences before publication.
            (Enum/reduce manifest {}
              (fn [[_ record] out]
                (let [names (Enum/map (:modules record) (fn [module] (Atom/to_string module)))
                      digests (Enum/reduce names {}
                                (fn [name acc]
                                  (let [digest (:sha256 (get modules name))]
                                    (when (nil? digest)
                                      (throw (ex-info "Image index omits a verified module" {})))
                                    (assoc acc name digest))))]
                  (assoc out (tuple (:key record) (:hash record))
                    {:modules names :digests digests}))))]
        (write-term! inventory-path {:version 2 :identities :binary
                                     :compiler-key (BeamLisp.AOTCache/compiler_key) :modules modules})
        (write-term! index-path {:version 1 :entries entries})
        (println (str "SDK-IMAGE-RESULT " (Jason/encode!
          {:units (count complete) :batches (count (Enum/chunk_every (to-list complete) 16))
           :jobs (min 4 jobs) :modules (count modules)})))
        (count modules))
      (finally (File/rm_rf! scratch)))))

(defn prime!
  "Prime source facts once before the compiler child, then carry the same
   content-addressed frames into the image and the next unit-store archive."
  [priv paths previous jobs]
  (File/rm_rf! (Path/join priv "parts"))
  (let [rows (execution/reduce! (min 4 jobs)
               (fn [path] (plan/prime-source! priv path previous))
               (fn [out _ row] (if row (assoc out (:hash row) row) out)) {} paths)
        reused (count (filter :reused? (vals rows)))]
    (println (str "SDK-PARTS-RESULT " (Jason/encode!
      {:contents (count rows) :reused reused :parsed (- (count rows) reused)})))
    (count rows)))
