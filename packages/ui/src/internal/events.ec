(ns ui.internal.events)

(defn keywordize-head
  "A decoded JSON event `[inc …]` → `[:inc …]`; a nested `[[assign k] v]`
   keywordizes the inner head as well. Non-list events pass through."
  [ev]
  (cond
    (and (or (list? ev) (vector? ev)) (seq ev))
      ;; build a VECTOR, not `(cons kw (map …))`: consing a keyword onto a lazy
      ;; seq makes an improper list that `nth`/`second`/`vec` cannot index.
      (let [head (first ev)
            head' (if (string? head) (keyword head) (keywordize-head head))
            tail (mapv keywordize-head (rest ev))]
        (into [head'] tail))
    :else ev))
