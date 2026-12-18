(ns ^:native dev.ask
  "Pure-Enchant unified code & API discoverability facade (`dev.ask`).

   Architecture:
     - Native kernel (`ec.idx/candidates`, `ec.idx/modules`, `ec.idx/doc`) runs
       the tight 24k-fn BM25 + 256-d cosine inner loop in ~5 ms.
     - Pure Enchant (`dev.ask.concepts`, `dev.ask.rank`, `dev.ask.guides`,
       `dev.ask.telemetry`) owns tokenization, stopwords, domain concept expansion,
       RRF fusion, visibility priors, per-namespace diversity, curated recipes,
       and persistent telemetry — all live-editable in the REPL!"
  (:require [clojure.string :as str]
            [dev.ask.concepts :as concepts]
            [dev.ask.rank :as rank]
            [dev.ask.guides :as guides]
            [dev.ask.telemetry :as telemetry]))

(defn search
  "Natural-language search over the indexed codebase & stdlib using pure-Enchant
   concept expansion + RRF ranking over native `ec.idx/candidates`."
  ([query] (search query {}))
  ([query {:keys [k pure ns include-private]
           :or   {k 10 pure false include-private false}}]
   (let [{:keys [orig weighted]} (concepts/expand-query query)
         cand-opts (cond-> {:k (max 120 (* k 12))
                            :pure (boolean pure)
                            :include_private (boolean include-private)}
                     (and (string? ns) (seq ns)) (assoc :ns ns))
         cands     (ec.idx/candidates weighted cand-opts)
         cap       (if (and (string? ns) (seq ns)) k 2)
         hits      (rank/rrf-rank cands orig {:k k :per-ns-cap cap})
         top-score (or (:score (first hits)) 0.0)
         zero?     (empty? hits)
         low-conf? (or zero? (< top-score 0.35))
         recipes   (when low-conf? (take 2 (guides/search-recipes query)))]
     (cond-> {:ok true :mode "search" :query query :count (count hits) :hits hits}
       low-conf?
       (assoc :low_confidence true
              :suggested_modules guides/top-level-module-hints
              :suggested_recipes (vec recipes)
              :hint "Low confidence hits. Call enchant_ask with mode='modules' (e.g. query='ui') or mode='guide' (topics: ui, graphics, liveview, io, datom, rig, logic, browser).")))))

(defn modules
  "List indexed modules directly from in-memory `ec.idx/modules` (<1 ms, no subprocess)."
  ([] (modules "" {}))
  ([prefix] (modules prefix {}))
  ([prefix {:keys [all tree] :or {all false tree false}}]
   (let [raw (ec.idx/modules (str (or prefix "")) {:all (boolean all)})
         p   (str (or prefix ""))
         res (if (or tree all)
               (vec (sort-by :name raw))
               (let [depth (if (empty? p) 1 (inc (count (str/split p #"\."))))]
                 (->> raw
                      (group-by (fn [m]
                                  (let [parts (str/split (str (:name m)) #"\.")]
                                    (str/join "." (take (min depth (count parts)) parts)))))
                      (map (fn [[grp items]]
                             (let [exact (first (filter #(= (:name %) grp) items))
                                   doc   (or (and exact (seq (:doc exact)) (:doc exact))
                                             (some #(when (seq (:doc %)) (:doc %)) items)
                                             "")]
                               {:name grp :doc doc :modules_in_group (count items)})))
                      (remove #(and (> (count raw) 1) (= (:name %) p)))
                      (sort-by :name)
                      vec)))]
     {:ok true :mode "modules" :prefix p :count (count res) :results res})))

(defn doc
  "Read indexed definition metadata & docstring in-memory (<0.1 ms, no subprocess)."
  [target]
  (let [res (ec.idx/doc (str (or target "")))]
    (assoc res :mode "doc")))

(defn guide
  "Return curated capability guides & runnable recipes for a topic or `'all'`."
  [topic]
  (let [t (str/lower-case (str (or topic "")))]
    (if (or (empty? t) (= t "all"))
      {:ok true :mode "guide" :topics (vec (sort (keys guides/guides))) :guides guides/guides}
      (if-let [g (get guides/guides t)]
        {:ok true :mode "guide" :topic t :guide g}
        (let [matches (guides/search-recipes t)]
          (if (seq matches)
            {:ok true :mode "guide" :topic t :matches matches}
            {:ok true :mode "guide" :topic t :error "unknown guide topic"
             :available_topics (vec (sort (keys guides/guides)))}))))))

(defn examples
  "Search curated runnable recipes and code examples matching a natural-language query."
  [query]
  (let [matches (guides/search-recipes query)]
    {:ok true :mode "examples" :query query :count (count matches) :recipes matches}))

(defn discover-fallback
  "Fallback helper for `enchant_repl_discover` when a namespace or symbol is not yet
   loaded in the live REPL. Searches the code index and returns a `:require_hint`."
  [kind target]
  (let [t (str (or target ""))]
    (when (seq t)
      (if (and (= kind "doc") (str/includes? t "/"))
        (let [d (doc t)]
          (when (:ok d)
            {:source       "index_fallback"
             :not_loaded   true
             :require_hint (str "(require '[" (:ns d) "])")
             :result       d}))
        (let [res (search t {:k 5})]
          (when (seq (:hits res))
            {:source       "index_fallback"
             :not_loaded   true
             :require_hint (str "(require '[" (:ns (first (:hits res))) "])")
             :hits         (:hits res)}))))))

(defn handle-request!
  "Unified dispatcher for MCP `enchant_ask` with persistent telemetry."
  [tracker args]
  (let [mode    (str (or (get args "mode") "search"))
        q       (str (or (get args "query") ""))
        k       (or (get args "k") 10)
        pure?   (boolean (get args "pure"))
        inc-pr? (boolean (get args "include_private"))
        ns-pfx  (get args "ns")
        tree?   (boolean (get args "tree"))
        res     (case mode
                  "guide"    (guide q)
                  "examples" (examples q)
                  "modules"  (modules q {:all inc-pr? :tree tree?})
                  "doc"      (doc q)
                  "callers"  (let [hits (ec.idx/callers q)]
                               {:ok true :mode "callers" :target q :count (count hits) :callers hits})
                  "impact"   (let [hits (ec.idx/impact q)]
                               {:ok true :mode "impact" :target q :count (count hits) :impacted hits})
                  "similar"  (let [ec-bin (or (ec.sys/env "EC_BIN")
                                              (if (ec.io.files/exists? "./bin/ec") "./bin/ec" "ec"))
                                   [out code] (ec.sys/cmd ec-bin ["similar" "--json" "-k" (str k) q])]
                               (if (= 0 code)
                                 (try (assoc (ec.data.json/decode out) :mode "similar")
                                      (catch _ {:ok false :mode "similar" :error "decode failed"}))
                                 {:ok false :mode "similar" :error (ec.str/trim out)}))
                  ;; default: "search"
                  (search q {:k k :pure pure? :ns ns-pfx :include-private inc-pr?}))]
    (telemetry/record! tracker mode q (boolean (:low_confidence res)) (= 0 (or (:count res) 1)))
    res))
