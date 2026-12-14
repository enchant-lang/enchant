(ns live.reactive-view
  "Frontier 4: Incremental DBSP / Attribute-Basis View Reactivity.

   Maintains a per-key versioned subtree cache so that updating Δ items in an
   N-item list re-renders and normalizes ONLY the Δ changed rows (O(Δ) render
   work), while returning the exact same `Value` pointer for all N-Δ unchanged
   rows.

   When the key sequence is unchanged (edits, toggles, status updates),
   `diff-update` bypasses O(N) sibling key-map reconciliation in `live.diff/diff`
   and runs `live.diff/diff` ONLY on the Δ changed child indices — achieving
   true end-to-end O(Δ) diffing with byte-identical patch ops! When keys are
   inserted, removed, or reordered, it falls back seamlessly to `live.diff/diff`
   (where unchanged rows still hit the O(1) `Op::Identical` short-circuit)."
  (:require [live.diff :as diff]))

(defn make-cache
  "Create an empty incremental list cache."
  []
  {:rows {} :keys []})

(defn memo-list
  "Incrementally project `items` into a normalized parent element `wrap-tag`
   with `wrap-attrs`, reusing cached normalized row subtrees by pointer identity
   whenever `(version-fn item)` matches the cached version for `(key-fn item)`.

   Returns `{:cache next-cache :tree normalized-tree :rendered k :reused m
             :same-keys? bool :changed [[idx old-node new-node] ...]}`."
  [cache items key-fn version-fn render-fn wrap-tag wrap-attrs]
  (let [prev-rows (or (:rows cache) {})
        prev-keys (or (:keys cache) [])
        n (count items)
        same-len? (= n (count prev-keys))]
    (loop [i 0
           next-rows prev-rows
           next-keys (if same-len? prev-keys [])
           out [wrap-tag (or wrap-attrs {})]
           rendered 0
           reused 0
           same-keys? same-len?
           changed []]
      (if (< i n)
        (let [item (nth items i)
              k (key-fn item)
              v (version-fn item)
              hit (get prev-rows k)
              key-match? (and same-keys? (= k (nth prev-keys i)))]
          (if (and hit (= (:ver hit) v))
            (recur (inc i)
                   next-rows
                   (if same-len? next-keys (conj next-keys k))
                   (conj out (:node hit))
                   rendered
                   (inc reused)
                   key-match?
                   changed)
            (let [node (diff/normalize (render-fn item))]
              (recur (inc i)
                     (assoc next-rows k {:ver v :node node})
                     (if same-len? next-keys (conj next-keys k))
                     (conj out node)
                     (inc rendered)
                     reused
                     key-match?
                     (if (and key-match? hit)
                       (conj changed [i (:node hit) node])
                       changed)))))
        {:cache {:rows (if same-keys?
                         next-rows
                         (reduce (fn [m k] (assoc m k (get next-rows k))) {} next-keys))
                 :keys (if same-keys? prev-keys (mapv key-fn items))}
         :tree out
         :rendered rendered
         :reused reused
         :same-keys? same-keys?
         :changed changed}))))

(defn diff-update
  "Apply an incremental update to `prev-state` (result of `diff-update` or nil)
   and return `{:cache ... :tree ... :ops ... :rendered k :reused m}` where
   `:ops` is the exact `live.diff/diff` patch vector from the previous tree
   to the new tree."
  [prev-state items key-fn version-fn render-fn wrap-tag wrap-attrs]
  (let [prev-cache (if prev-state (:cache prev-state) (make-cache))
        prev-tree (when prev-state (:tree prev-state))
        res (memo-list prev-cache items key-fn version-fn render-fn wrap-tag wrap-attrs)
        ops (cond
              (nil? prev-tree) []
              (:same-keys? res)
                (let [ch (:changed res)
                      nc (count ch)]
                  (loop [j 0 acc []]
                    (if (< j nc)
                      (let [entry (nth ch j)
                            idx (nth entry 0)
                            old-n (nth entry 1)
                            new-n (nth entry 2)
                            sub-ops (diff/diff [idx] old-n new-n)]
                        (recur (inc j) (into acc sub-ops)))
                      acc)))
              :else
                (diff/diff prev-tree (:tree res)))]
    (assoc res :ops ops)))
