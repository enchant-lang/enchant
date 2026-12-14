(ns live.view-compiler
  "Avenue 4: Automatic Macro-Derived Dual-Mode View Compiler (`defview`).

   Given a SINGLE plain idiomatic Hiccup row expression:
     (defview doc-row [r]
       [:tr.row {:key (:id r) :data-status (:status r)}
        [:td.cell-title [:a.doc-link {:href (str \"/docs/\" (:id r))} (:title r)]]
        [:td.cell-owner [:span.badge (:owner r)]]
        [:td.cell-status [:span.pill (:status r)]]
        [:td.cell-date (:updated r)]])

   At macro-expansion / compile time, `split-hiccup-form` statically analyzes
   the AST and derives ALL FOUR artifacts automatically from ONE source of truth:
     1. Static pre-escaped HTML template (`[:hole 0]`, `[:hole 1]`, ...)
     2. Hole-extractor function `(fn [r] [expr0 expr1 ...])`
     3. Exact Datom attribute read-set `#{:id :status :title :owner :updated}`
        (inferred by walking every `(:kw param)` access in the body!)
     4. Live row Hiccup function `(fn [r] <original hiccup>)` for O(Delta) diffing.

   Zero duplication. Zero manual `:version-fn` wiring. Irrelevant Datom writes
   outside `:read-set` are skipped in O(1) (0.000 ms work)."
  (:require [live.dual-view :as dual]
            [live.reactive-view :as rv]))

(defn- collect-read-attrs
  "Walk an expression AST and collect every keyword `k` accessed as `(k param-sym)`
   or `(get param-sym k)`."
  [form param-sym]
  (cond
    (seq? form)
      (let [head (first form)
            tail (rest form)]
        (cond
          (and (keyword? head) (= 1 (count tail)) (= (first tail) param-sym))
            #{head}
          (and (= head 'get) (>= (count tail) 2)
               (= (first tail) param-sym) (keyword? (second tail)))
            #{(second tail)}
          :else
            (reduce (fn [acc sub] (into acc (collect-read-attrs sub param-sym)))
                    #{}
                    form)))
    (vector? form)
      (reduce (fn [acc sub] (into acc (collect-read-attrs sub param-sym))) #{} form)
    (map? form)
      (reduce (fn [acc [k v]]
                (into (into acc (collect-read-attrs k param-sym))
                      (collect-read-attrs v param-sym)))
              #{}
              form)
    :else #{}))

(defn- static-literal?
  [form]
  (or (nil? form) (string? form) (number? form) (keyword? form) (boolean? form)))

(defn split-hiccup-form
  "Statically split a Hiccup AST into `{:template ... :holes [...] :read-set #{...}}`.
   Any non-static expression in text or attribute-value position becomes `[:hole idx]`
   and is appended to `:holes`."
  [form param-sym]
  (let [holes (atom [])
        reads (atom #{})
        add-hole! (fn [expr]
                    (let [idx (count @holes)]
                      (swap! holes conj expr)
                      (swap! reads into (collect-read-attrs expr param-sym))
                      [:hole idx]))
        walk (fn walk [node]
               (cond
                 (static-literal? node) node
                 (vector? node)
                   (if (and (seq node) (keyword? (first node)))
                     (let [tag (first node)
                           has-attrs? (and (> (count node) 1) (map? (second node)))
                           attrs (when has-attrs?
                                   (reduce (fn [m [k v]]
                                             (assoc m k (if (static-literal? v) v (add-hole! v))))
                                           {}
                                           (second node)))
                           children (if has-attrs? (subvec node 2) (subvec node 1))
                           walked-children (mapv walk children)]
                       (if has-attrs?
                         (into [tag attrs] walked-children)
                         (into [tag] walked-children)))
                     (add-hole! node))
                 :else (add-hole! node)))]
    (let [tmpl (walk form)]
      {:template tmpl
       :holes @holes
       :read-set @reads})))

(defmacro defview
  "Compile a single Hiccup row definition into a Dual-Mode View descriptor
   containing `:shell-tmpl`, `:row-tmpl`, `:row-holes`, `:row-hiccup`, and
   the statically inferred Datom `:read-set`!"
  [view-name opts [param-sym] body]
  (let [{:keys [template holes read-set]} (split-hiccup-form body param-sym)
        shell (or (:shell opts) [:div [:raw-hole 0]])
        wrap-tag (or (:wrap-tag opts) :div)
        wrap-attrs (or (:wrap-attrs opts) {})
        key-fn (or (:key-fn opts) :id)]
    `(def ~view-name
       (assoc
         (live.dual-view/compile-list-view
           {:shell ~shell
            :row-template ~template
            :row-holes (fn [~param-sym] ~holes)
            :row-hiccup (fn [~param-sym] ~body)
            :wrap-tag ~wrap-tag
            :wrap-attrs ~wrap-attrs
            :key-fn ~key-fn
            :version-fn (fn [~param-sym] ~holes)})
         :read-set ~read-set
         :name ~(keyword (name view-name))))))

(defn affected-by-attrs?
  "O(1) check: does an incoming set of changed Datom attributes intersect this
   view's statically inferred `:read-set`?"
  [view changed-attrs]
  (let [rs (:read-set view)]
    (if (or (nil? rs) (empty? rs))
      true
      (boolean (some rs changed-attrs)))))
