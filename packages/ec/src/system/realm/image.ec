(ns ^:native ec.system.realm.image)

;; ============================================================================
;; ec.system.realm.image — Self-Hosted Content-Addressed `.ecimg` Module Cache &
;;                  Zero-RC `TAG_IMMORTAL` Promotion Planner
;;
;; Hashes every source module with SHA-256 so incremental image builds skip
;; unchanged namespaces in O(1), and identifies read-only constant tables ready
;; for `TAG_IMMORTAL` zero-atomic-RC promotion.
;; ============================================================================

(defn hash-source [src]
  (ec.io.crypto/hex-encode (ec.io.crypto/sha256 src)))

(defn plan-incremental
  "Compare `prev-manifest` ({path -> {:sha256 :defs :immortal-candidates}})
   against `files-map` ({path -> source-string}).
   Returns `{:rebuild [paths...] :cached [paths...] :manifest next-manifest}`."
  [prev-manifest files-map]
  (reduce
    (fn [acc pair]
      (let [path (first pair)
            src  (second pair)
            h    (hash-source src)
            old  (get prev-manifest path)]
        (if (and old (= (:sha256 old) h))
          (-> acc
              (assoc :cached (conj (:cached acc) path))
              (assoc-in [:manifest path] old))
          (let [info  (ec.anf/inspect src)
                forms (:forms info)
                cands (vec (filter (fn [f] (= (:head f) "def")) forms))
                entry {:sha256              h
                       :defs                (count (:summaries info))
                       :immortal-candidates (mapv :name cands)}]
            (-> acc
                (assoc :rebuild (conj (:rebuild acc) path))
                (assoc-in [:manifest path] entry))))))
    {:rebuild [] :cached [] :manifest {}}
    (vec files-map)))
