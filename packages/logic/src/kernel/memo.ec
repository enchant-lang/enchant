(ns logic.kernel.memo)

;; A declaration can have many independent subproofs. Rotate the working
;; set instead of reserving all entries for the start of the declaration.
(defn lookup [cache k]
  (let [current @cache]
    (or (get current k) (get (:previous current) k))))

(defn remember! [cache k v]
  (let [current @cache]
    (if (< (count current) 2048)
      (do
        ;; Release the atom's reference before assoc so ChampMap sees rc == 1
        ;; and mutates in place (FBIP) instead of path-copying on every write.
        (reset! cache nil)
        (reset! cache (assoc current k v)))
      (reset! cache {:generation (inc (get current :generation 0))
                     :previous (dissoc current :generation :previous)
                     k v})))
  v)

;; A hit in the previous generation can survive one more rotation.
;; Only reduction uses this policy. Scope numbering and inference
;; keep non-mutating lookups.
(defn promote! [cache k]
  (let [current @cache]
    (or (get current k)
        (when-let [old (get (:previous current) k)]
          (remember! cache k old)))))

(defn scope! [cache ctx]
  ;; Never reuse a scope number across eviction. An outer inference
  ;; frame may still be using it when a recursive check returns.
  (let [key [:scope ctx]]
    (or (lookup cache key)
        (remember! cache key [(get @cache :generation 0) (count @cache)]))))

(defn scope-step! [cache parent domain]
  ;; Extend a previously interned scope by one binder without re-hashing
  ;; the tail context. Parent IDs are never reused across eviction.
  (let [key [:scope-step parent domain]]
    (or (lookup cache key)
        (remember! cache key [(get @cache :generation 0) (count @cache)]))))

(defn entries [cache]
  (if cache
    (let [current @cache]
      (+ (count (dissoc current :generation :previous)) (count (:previous current))))
    0))
