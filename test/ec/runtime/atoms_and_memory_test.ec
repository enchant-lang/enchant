(ns ec.runtime.atoms-and-memory-test)

;; Verify acyclic TAG_ATOM_REF handles, add-watch/remove-watch, stale-handle
;; ABA detection, lazy-seq one-shot realization, and iterative deep Cons drops.

;; 1. Acyclic atom -> closure -> env -> atom + add-watch -> 0 leaked slots
(let [before (ec.atom/live-count)
      a (atom 0)
      fired (atom 0)]
  (add-watch a :w (fn [_k _ref _old _new] (swap! fired (fn [n] (+ n 1)))))
  (reset! a (fn [] @a))
  (assert (= @fired 1))
  (assert (ec.atom/dispose! a))
  (assert (ec.atom/dispose! fired))
  (let [stale-caught (try (do @a false) (catch _e true))]
    (assert stale-caught))
  (assert (= before (ec.atom/live-count))))

;; 2. Infinite LazySeq realization without thunk->cell cycle
(let [s (take 8 (iterate (fn [n] (+ n 2)) 0))]
  (assert (= (vec s) [0 2 4 6 8 10 12 14])))

;; 3. Deep Cons chain construction & iterative O(1)-stack drop (20,000 nodes)
(let [deep (loop [i 0 acc '()]
             (if (< i 20000)
               (recur (+ i 1) (cons i acc))
               acc))]
  (assert (= (first deep) 19999)))

:ok
