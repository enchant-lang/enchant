(ns live.multiverse
  "Layer 2: Reactive Facade over `datom.db.multiverse` (Frontier 2).

   Preserves 100% backward compatibility for callers of `live.multiverse/*`
   while placing the core Z-set time-travel and zero-copy overlay engine in
   Layer 1 (`datom.db.multiverse`). Also provides `rewind-with-wire-patch!` and
   `fast-forward-with-wire-patch!` to stream O(Δ) time-travel frames directly
   to connected browsers."
  (:require [datom.db.multiverse :as dm]
            [live.wire-patch :as wp]))

(def create-world dm/create-world)
(def current-tx dm/current-tx)
(def col-id dm/col-id)
(def get-entity dm/get-entity)
(def history-count dm/history-count)
(def transact! dm/transact!)
(def rewind-to! dm/rewind-to!)
(def fast-forward-to! dm/fast-forward-to!)
(def fork-branch dm/fork-branch)
(def branch-transact! dm/branch-transact!)
(def branch-get dm/branch-get)
(def branch-diff dm/branch-diff)
(def commit-branch! dm/commit-branch!)
(def discard-branch! dm/discard-branch!)

(defn rewind-with-wire-patch!
  "Rewind `world` to `target-tx` in O(Δ) and immediately encode the applied
   inverse deltas into a Frontier 1 wire-patch frame for live UI time-travel."
  [world wire-tpl target-tx]
  (let [res (dm/rewind-to! world target-tx)]
    (assoc res :wire (wp/encode-slot-patches-batch wire-tpl (:deltas res)))))

(defn fast-forward-with-wire-patch!
  "Fast-forward `world` to `target-tx` in O(Δ) and immediately encode the applied
   forward deltas into a Frontier 1 wire-patch frame for live UI time-travel."
  [world wire-tpl target-tx]
  (let [res (dm/fast-forward-to! world target-tx)]
    (assoc res :wire (wp/encode-slot-patches-batch wire-tpl (:deltas res)))))
