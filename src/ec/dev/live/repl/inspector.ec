(ns ^:native ec.dev.live.repl.inspector)

;; ============================================================================
;; ec.dev.live.repl.inspector — Moldable Smalltalk-Style Live Object Inspector
;;
;; 100% pure Enchant.
;; Provides bounded, path-navigable inspection for both humans and agents:
;;   - `Inspectable` protocol so any library/app can attach custom live views
;;   - `views`        — list available views for any live value
;;   - `inspect`      — inspect a value (optionally drilling down by `:path`
;;                      and choosing a view like `:summary`, `:keys`, `:proof`,
;;                      `:protocol-methods`, `:actor`, `:atom`)
;;   - `summarize`    — bounded structural preview (never blows agent context!)
;; ============================================================================

(defprotocol Inspectable
  (inspect-views [this])
  (inspect-view [this view-kw opts]))

(defn- opt-int [opts k default]
  (let [v (get opts k)]
    (if (int? v) v default)))

(defn summarize
  "Bounded structural summary of any Enchant value so neither terminals nor
   agent context windows are flooded by huge collections."
  ([v] (summarize v {}))
  ([v opts]
   (let [max-depth (opt-int opts :max-depth 3)
         max-items (opt-int opts :max-items 16)
         max-str   (opt-int opts :max-str 160)]
     (cond
       (nil? v) nil
       (or (boolean? v) (int? v) (float? v) (keyword? v) (symbol? v)) v

       (string? v)
       (if (> (count v) max-str)
         (str (ec.str/subs v 0 max-str) "... (" (count v) " chars)")
         v)

       (atom? v)
       {:__inspect :atom
        :value (if (<= max-depth 0) "<atom>" (summarize @v (assoc opts :max-depth (- max-depth 1))))}

       (ec.runtime.process/pid? v)
       {:__inspect :pid
        :pid       (str v)
        :alive?    (ec.runtime.process/alive? v)}

       (fn? v)
       {:__inspect :fn
        :type-tag  (ec.env/type-tag v)
        :source    (let [s (ec.fn/source v)]
                     (when (string? s)
                       (if (> (count s) max-str)
                         (str (ec.str/subs s 0 max-str) "...")
                         s)))}

       (<= max-depth 0)
       (cond
         (map? v)    (str "{... " (count v) " entries}")
         (vector? v) (str "[... " (count v) " items]")
         (set? v)    (str "#{... " (count v) " items}")
         (list? v)   (str "(... " (count v) " items)")
         :else       (pr-str v))

       (map? v)
       (let [ks     (vec (keys v))
             n      (count ks)
             shown  (if (> n max-items) (ec.vec/subvec ks 0 max-items) ks)
             sub-op (assoc opts :max-depth (- max-depth 1))
             base   (reduce (fn [acc k]
                              (assoc acc k (summarize (get v k) sub-op)))
                            {}
                            shown)]
         (if (> n max-items)
           (assoc base :__truncated (- n max-items))
           base))

       (vector? v)
       (let [n      (count v)
             shown  (if (> n max-items) (ec.vec/subvec v 0 max-items) v)
             sub-op (assoc opts :max-depth (- max-depth 1))
             items  (mapv (fn [x] (summarize x sub-op)) shown)]
         (if (> n max-items)
           (conj items (str "... +" (- n max-items) " more"))
           items))

       (or (list? v) (seq? v))
       (let [xs     (vec (take (+ max-items 1) v))
             n      (count xs)
             sub-op (assoc opts :max-depth (- max-depth 1))
             shown  (if (> n max-items) (ec.vec/subvec xs 0 max-items) xs)
             items  (mapv (fn [x] (summarize x sub-op)) shown)]
         (if (> n max-items)
           (conj items "... (more)")
           items))

       (set? v)
       (let [xs     (vec v)
             n      (count xs)
             shown  (if (> n max-items) (ec.vec/subvec xs 0 max-items) xs)
             sub-op (assoc opts :max-depth (- max-depth 1))]
         {:__inspect :set
          :count     n
          :items     (mapv (fn [x] (summarize x sub-op)) shown)
          :truncated (if (> n max-items) (- n max-items) 0)})

       :else
       (let [s (pr-str v)]
         (if (> (count s) max-str)
           (str (ec.str/subs s 0 max-str) "...")
           s))))))

(defn drill
  "Navigate inside a live value `v` along `path` (vector of map keys, vector
   indices, or `:deref` for atoms)."
  [v path]
  (reduce (fn [cur step]
            (cond
              (nil? cur) nil
              (and (= step :deref) (atom? cur)) @cur
              (atom? cur) (get @cur step)
              (and (int? step) (or (vector? cur) (list? cur) (seq? cur)))
              (try (nth cur step) (catch _ nil))
              (map? cur) (get cur step)
              :else nil))
          v
          path))

(defn protocol-methods-for
  "Smalltalk `respondsTo:` — return all protocol methods implemented for `v`'s runtime type tag."
  [v]
  (let [tt    (ec.env/type-tag v)
        impls (ec.env/protocol-impls)]
    (vec (sort
           (reduce (fn [acc entry]
                     (let [mname (first entry)
                           tags  (second entry)]
                       (if (some (fn [t] (or (= t tt) (= t "default"))) tags)
                         (conj acc mname)
                         acc)))
                   []
                   impls)))))

(defn default-views-for [v]
  (let [base [:summary :protocol-methods]]
    (cond
      (map? v)          (conj base :keys :raw)
      (vector? v)       (conj base :indexed :raw)
      (atom? v)         (conj base :atom)
      (ec.runtime.process/pid? v)  (conj base :actor)
      (fn? v)           (conj base :source :proof)
      :else             (conj base :raw))))

(defn- render-default-view [v view-kw opts]
  (case view-kw
    :summary
    {:type-tag (ec.env/type-tag v)
     :count    (when (or (map? v) (vector? v) (set? v) (list? v) (string? v)) (count v))
     :preview  (summarize v opts)}

    :keys
    (if (map? v)
      {:count (count v)
       :keys  (vec (keys v))}
      {:error "not a map"})

    :indexed
    (if (vector? v)
      (let [max-items (opt-int opts :max-items 20)
            n         (count v)
            lim       (if (< n max-items) n max-items)]
        {:count n
         :rows  (loop [i 0 acc []]
                  (if (>= i lim)
                    acc
                    (recur (+ i 1)
                           (conj acc {:index i :value (summarize (nth v i) (assoc opts :max-depth 2))}))))})
      {:error "not a vector"})

    :atom
    (if (atom? v)
      {:type-tag "atom"
       :value    (summarize @v opts)}
      {:error "not an atom"})

    :actor
    (if (ec.runtime.process/pid? v)
      {:pid    (str v)
       :alive? (ec.runtime.process/alive? v)}
      {:error "not a pid"})

    :source
    (let [s (ec.fn/source v)]
      {:source s})

    :proof
    (let [s (ec.fn/source v)]
      (if (string? s)
        (let [info (ec.anf/inspect s)]
          {:summaries (:summaries info)
           :witnesses (:witnesses (:deep info))
           :aara      (:aara (:deep info))})
        {:error "no source available for proof inspection"}))

    :protocol-methods
    {:type-tag (ec.env/type-tag v)
     :methods  (protocol-methods-for v)}

    :raw
    {:type-tag (ec.env/type-tag v)
     :pr-str   (let [s (pr-str v)
                     m (opt-int opts :max-str 500)]
                 (if (> (count s) m)
                   (str (ec.str/subs s 0 m) "... (" (count s) " chars)")
                   s))}

    {:type-tag (ec.env/type-tag v)
     :preview  (summarize v opts)}))

(defn views
  "List all inspector views available for live value `v` (including custom `Inspectable` views)."
  [v]
  (let [custom (try (inspect-views v) (catch _ nil))]
    (if (vector? custom)
      custom
      (default-views-for v))))

(defn inspect
  "Inspect any live value `v` with optional `opts`:
     :path      vector of keys/indices/`:deref` to drill into first
     :view      keyword view name (default `:summary`)
     :max-depth int (default 3)
     :max-items int (default 16)
     :max-str   int (default 160)"
  ([v] (inspect v {}))
  ([v opts]
   (let [path    (or (:path opts) [])
         target  (if (empty? path) v (drill v path))
         view-kw (or (:view opts) :summary)
         avail   (views target)
         body    (try
                   (inspect-view target view-kw opts)
                   (catch _
                     (render-default-view target view-kw opts)))]
     {:ok       true
      :path     path
      :type-tag (ec.env/type-tag target)
      :view     view-kw
      :views    avail
      :data     body})))
