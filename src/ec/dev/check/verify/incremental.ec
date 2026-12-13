;; src/ec/dev/check/verify/incremental.ec — DBSP Z-Set Incremental Workspace Verifier.
;; Maintains a persistent Z-set of verification findings across a multi-file workspace:
;;   - Full pass: O(N) over all workspace files.
;;   - Delta pass (`apply-delta`): O(|Δ|) — only re-verifies files whose content changed,
;;     retracting old findings (-1) and inserting new findings (+1) in the Z-set!
(ns ^:native ec.dev.check.verify.incremental
  (:require [ec.dev.check.verify :as verify]))

(defn new-state
  "Create an empty DBSP incremental verifier state."
  []
  {:files {}          ;; path -> {:src str :findings vec}
   :zset  {}          ;; finding-map -> multiplicity (integer weight)
   :reverified 0})

(defn- zset-add [zset findings weight]
  (reduce
    (fn [z f]
      (let [next-w (+ (get z f 0) weight)]
        (if (zero? next-w)
          (dissoc z f)
          (assoc z f next-w))))
    zset
    findings))

(defn apply-delta
  "Incrementally update verifier `state` with `changed-files` (map of `path -> new-src-or-nil`).
   - If `new-src` equals the cached source for `path`, skips re-verification (0 work).
   - If `new-src` is `nil`, retracts the deleted file's findings (-1).
   - Otherwise, retracts old findings (-1), runs `ec.dev.check.verify/audit-source` ONLY on `path`,
     and inserts new findings (+1) into the Z-set."
  ([state changed-files] (apply-delta state changed-files nil))
  ([state changed-files custom-rules]
   (reduce-kv
     (fn [st path new-src]
       (let [prev (get (:files st) path)]
         (cond
           (and prev (= (:src prev) new-src))
           st

           (nil? new-src)
           (if prev
             (-> st
                 (update :files dissoc path)
                 (update :zset zset-add (:findings prev) -1))
             st)

           :else
           (let [rep (verify/audit-source path new-src custom-rules)
                 new-fs (:findings rep)
                 old-fs (if prev (:findings prev) [])]
             (-> st
                 (assoc-in [:files path] {:src new-src :findings new-fs})
                 (update :zset zset-add old-fs -1)
                 (update :zset zset-add new-fs +1)
                 (update :reverified inc))))))
     (assoc state :reverified 0)
     changed-files)))

(defn active-findings
  "Return the vector of all currently active findings (Z-set entries with weight > 0)."
  [state]
  (reduce-kv
    (fn [acc f w]
      (if (pos? w) (conj acc f) acc))
    []
    (:zset state)))
