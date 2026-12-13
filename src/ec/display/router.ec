(ns ^:native ec.display.router)

;; ============================================================================
;; ec.display.router — Pure-Enchant Isomorphic URL Parser & Route Pattern Matcher
;;
;; Runs identically on Native SSR servers AND inside `enchant-browser.wasm`!
;; Zero dynamic atom interning (all captured route params & query keys are
;; safe strings, immune to untrusted-URL atom-table exhaustion).
;; Supports:
;;   - Path patterns with `:param` captures (e.g. `"/orders/:id"`, `"/e/:lib/:id"`)
;;   - Catch-all `*rest` tail segment
;;   - Query string parsing (`"?tab=risk&sort=asc"` -> `{"tab" "risk" "sort" "asc"}`)
;; ============================================================================

(defn parse-query
  "Parse a URL query string (`\"a=1&b=two\"`) into a string-keyed map."
  [qs]
  (if (or (nil? qs) (= qs ""))
    {}
    (let [parts (ec.str/split qs "&")]
      (reduce (fn [m kv]
                (if (= kv "")
                  m
                  (let [ps (ec.str/split kv "=")
                        k  (first ps)
                        v  (if (> (count ps) 1) (second ps) "")]
                    (assoc m k v))))
              {}
              parts))))

(defn parse-url
  "Split `raw-url` (e.g. `\"/orders/42?tab=risk\"`) into `{:path :query :raw}`."
  [raw-url]
  (let [raw   (if (and (string? raw-url) (> (count raw-url) 0)) raw-url "/")
        parts (ec.str/split raw "?")
        path  (let [p (first parts)] (if (or (nil? p) (= p "")) "/" p))
        qs    (if (> (count parts) 1) (second parts) "")]
    {:path  path
     :query (parse-query qs)
     :raw   raw}))

(defn split-segments
  "Split a URL path into non-empty path segments."
  [p]
  (let [clean   (or p "/")
        trimmed (if (and (> (count clean) 0) (= (ec.str/subs clean 0 1) "/"))
                  (ec.str/subs clean 1 (count clean))
                  clean)]
    (if (= trimmed "")
      []
      (vec (filter (fn [s] (not= s "")) (ec.str/split trimmed "/"))))))

(defn match-pattern
  "Match `pattern` (e.g. `\"/orders/:id\"`) against `req-path`.
   Returns string-keyed params map (e.g. `{\"id\" \"42\"}`) on match, or `nil`."
  [pattern req-path]
  (let [p-segs (split-segments pattern)
        r-segs (split-segments req-path)
        pn     (count p-segs)
        rn     (count r-segs)]
    (loop [i 0 params {}]
      (cond
        (and (= i pn) (= i rn))
        params

        (>= i pn)
        nil

        :else
        (let [ps (nth p-segs i)]
          (cond
            (ec.str/starts-with? ps "*")
            (let [k    (ec.str/subs ps 1 (count ps))
                  tail (reduce (fn [acc j]
                                 (let [seg (nth r-segs j)]
                                   (if (= acc "") seg (str acc "/" seg))))
                               ""
                               (range i rn))]
              (assoc params k tail))

            (>= i rn)
            nil

            (ec.str/starts-with? ps ":")
            (let [k (ec.str/subs ps 1 (count ps))]
              (recur (+ i 1) (assoc params k (nth r-segs i))))

            (= ps (nth r-segs i))
            (recur (+ i 1) params)

            :else nil))))))

(defn match-route
  "Match `raw-url` against `routes` (`[[pattern view-fn] ...]`), falling back
   to `fallback-view` (or the first route). Returns `{:pattern :view :params :path :query}`."
  [routes raw-url fallback-view]
  (let [parsed (parse-url raw-url)
        path   (:path parsed)
        query  (:query parsed)
        hit    (reduce (fn [found pair]
                         (if (some? found)
                           found
                           (let [pat (first pair)
                                 vfn (second pair)
                                 pm  (match-pattern pat path)]
                             (when (some? pm)
                               {:pattern pat :view vfn :params pm :path path :query query}))))
                       nil
                       (or routes []))]
    (or hit
        (when (some? fallback-view)
          {:pattern path :view fallback-view :params {} :path path :query query})
        (when (and (vector? routes) (> (count routes) 0))
          (let [f (first routes)]
            {:pattern (first f) :view (second f) :params {} :path path :query query}))
        {:pattern "/" :view (fn [_] [:div "Not Found"]) :params {} :path path :query query})))
