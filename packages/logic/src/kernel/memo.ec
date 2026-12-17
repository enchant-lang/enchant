(ns logic.kernel.memo)

;; A declaration can have many independent subproofs. Rotate the working
;; set instead of reserving all entries for the start of the declaration.
(defn lookup [cache k]
  (let [current @cache]
    (or (get current k)
        (when-let [prev (:previous current)] (get prev k)))))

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
        (when-let [prev (:previous current)]
          (when-let [old (get prev k)]
            (if (< (count current) 2048)
              (do (reset! cache nil)
                  (reset! cache (assoc current k old)))
              (reset! cache {:generation (inc (get current :generation 0))
                             :previous (dissoc current :generation :previous)
                             k old}))
            old)))))

(defn scope! [cache ctx]
  ;; Never reuse a scope number across eviction. An outer inference
  ;; frame may still be using it when a recursive check returns.
  (if (empty? ctx)
    0
    (let [key [:scope ctx]
          current @cache]
      (or (get current key)
          (when-let [prev (:previous current)] (get prev key))
          (let [cnt (count current)
                gen (get current :generation 0)
                id (+ 1 (bit-or (bit-shift-left gen 20) cnt))]
            (if (< cnt 2048)
              (do (reset! cache nil)
                  (reset! cache (assoc current key id)))
              (reset! cache {:generation (inc gen)
                             :previous (dissoc current :generation :previous)
                             key id}))
            id)))))

(defn scope-step! [cache parent domain]
  ;; Extend a previously interned scope by one binder without re-hashing
  ;; the tail context. Parent IDs are never reused across eviction.
  (let [key [:scope-step parent domain]
        current @cache]
    (or (get current key)
        (when-let [prev (:previous current)] (get prev key))
        (let [cnt (count current)
              gen (get current :generation 0)
              id (+ 1 (bit-or (bit-shift-left gen 20) cnt))]
          (if (< cnt 2048)
            (do (reset! cache nil)
                (reset! cache (assoc current key id)))
            (reset! cache {:generation (inc gen)
                           :previous (dissoc current :generation :previous)
                           key id}))
          id))))

(defn entries [cache]
  (if cache
    (let [current @cache]
      (+ (count (dissoc current :generation :previous)) (count (:previous current))))
    0))
