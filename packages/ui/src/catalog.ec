; ui/catalog.bl — parts: a kind, its facts, its behavior, and one declaration.
;
; ── The idea ──────────────────────────────────────────────────────────
;
; `part` builds one element of a declared kind (ui.style). Its attributes
; ARE the witnesses of its facts (ui.behavior.state), so the stylesheet, a screen
; reader, a test and an agent all read the same thing:
;
;   (part :option {:facts {:selected true :cursor false}
;                  :on-click [:assign :who "ada"]}
;     "Ada Lovelace")
;   → [:div {:data-part "option" :role "option" :aria-selected "true" …} "Ada Lovelace"]
;
; Options `part` consumes:
;   :facts {fact value}     through ui.behavior.state, never as raw attributes
;   :paint [tone weight]    the paint this part takes (ui.style.color)
;   :fold  spec             its behavior, as data (ui.behavior.interaction/make), carried
;                           to the page host as data-fold
;   :as    tag              override the kind's element
; Everything else is an ordinary attribute, including live's `:on-*` event
; terms, so a part works under `live.socket` unchanged.
;
; `defpart` declares a component: an ordinary function, plus its declaration
; kept as DATA. The declaration is the one annotation both catalogues read
; (the `:ui` key): an id, a family, what it is for, authored examples — and
; its parameters and facts, from which every state is ENUMERATED rather than
; remembered (`specimens`).

(ns ui.catalog
  (:require [ui.behavior.state :as fact]
            [ui.behavior.interaction :as fold]
            [ui.style :as look]))

;; ── data → the attribute text the page host reads ───────────────────

(defn text-of [v] (if (keyword? v) (name v) (str v)))

(defn json
  "Closed data as JSON text: keywords as their names, integers, strings,
   booleans, nil, vectors and maps. What a fold spec is made of."
  [v]
  (cond (nil? v) "null"
        (= v true) "true"
        (= v false) "false"
        (number? v) (str v)
        (keyword? v) (pr-str (name v))
        (string? v) (pr-str v)
        (map? v) (str "{" (join "," (map (fn [k] (str (json (if (keyword? k) (name k) (str k))) ":" (json (get v k))))
                                         (sort-by (fn [k] (if (keyword? k) (name k) (str k))) (keys v)))) "}")
        :else (str "[" (join "," (map json v)) "]")))

;; ── part ────────────────────────────────────────────────────────────

(defn- child
  "A child as every host can take it: a lazy seq is realized here, once."
  [c]
  (if (or (vector? c) (string? c) (nil? c) (number? c)) c (apply list c)))

(defn part
  "(part kind {opts}? child …) → one hiccup element of that kind."
  [kind & args]
  (when-not (look/kind? kind)
    (throw (str "ui.catalog: " (pr-str kind) " is not a declared kind (see ui.style/deflook)")))
  (let [a0 (first args)
        has-opts (map? a0)
        opts (if has-opts a0 {})
        m (look/meta-of kind)
        o (assoc (dissoc opts :facts :paint :fold :as) :data-part (name kind))
        o (if (and (some? (:role m)) (not (contains? opts :role))) (assoc o :role (:role m)) o)
        o (if (contains? opts :facts) (fact/into-attrs o (get opts :facts)) o)
        o (if (some? (get opts :paint))
            (let [p (get opts :paint)] (assoc o :data-paint (str (name (nth p 0)) "-" (name (nth p 1)))))
            o)
        o (if (some? (get opts :fold)) (assoc o :data-fold (json (fold/check-spec! (get opts :fold)))) o)
        tag (or (get opts :as) (:tag m) :div)]
    (loop [cs (if has-opts (rest args) args) acc [tag o]]
      (if (empty? cs) acc (recur (rest cs) (conj acc (child (first cs))))))))

(defn opts-of "The options map of a part's arguments, or {}." [args]
  (if (and (seq args) (map? (first args))) (first args) {}))

(defn body-of "The children of a part's arguments." [args]
  (if (and (seq args) (map? (first args))) (rest args) args))

;; ── defpart: the declaration, as a function and as data ─────────────

;; id → declaration, for every part declared with defpart. `defonce`, for the
;; same reason as ui.style's registry.
(defonce registry (atom {}))

(defn declare!
  "Record a part's declaration. Its kind must exist and its facts must have
   witnesses; both are refused here, when the namespace loads."
  [decl]
  (when-not (look/kind? (:kind decl))
    (throw (str "ui.catalog: " (:id decl) " is of kind " (pr-str (:kind decl)) ", which is not declared")))
  (doseq [f (:facts decl)] (fact/check! f))
  (when (some? (:fold decl)) (fold/check-spec! (:fold decl)))
  (swap! registry (fn [r] (assoc r (:id decl) decl)))
  ;; read from a published copy, as ui.style's registry is: an atom's read
  ;; copies the whole value, and an explorer reads the catalogue every render
  (persistent_term/put :loom.part/registry @registry)
  (persistent_term/put :loom.part/catalog nil)
  decl)

(defn- reg []
  (let [r (persistent_term/get :loom.part/registry nil)] (if (nil? r) @registry r)))

(defn declaration "The declaration of a part, by id." [id] (get (reg) id))

(defn catalog
  "Every declared part, by family then title: what an explorer lists."
  []
  (let [c (persistent_term/get :loom.part/catalog nil)]
    (if (some? c) c
      (let [c (vec (sort-by (fn [d] (str (:family d) "/" (:title d))) (vals (reg))))]
        (persistent_term/put :loom.part/catalog c)
        c))))

(defn- title-case [s]
  (if (= "" s) s (str (upper-case (subs s 0 1)) (subs s 1))))

(defn ui-of
  "The :ui annotation of a part: the declaration with its defaults filled in.
   Public because `defpart` expands to a call to it."
  [ns-name sym doc decl]
  (let [nm (str sym)
        kind (:kind decl)]
    (merge {:id (str ns-name "/" nm)
            :ns ns-name :name nm
            :title (title-case nm)
            :family (title-case (name kind))
            :use (or doc "")
            :kind kind
            :facts [] :params {} :examples [] :where []}
           decl)))

(defmacro defpart
  "(defpart name \"what it is for\" {declaration} [params] body…)

   Defines `name` as an ordinary function, and records its declaration:

     :kind      the kind of its root part                     (required)
     :facts     [fact …] the facts it can show
     :params    {param [value …]} the options that change how it appears
     :fold      its behavior, as a fold spec
     :sample    arguments for a specimen when no example is given
     :examples  [{:state \"label\" :args [arg …]}] the states worth a title
     :id :family :title :use :where   override the derived annotation

   The recorded map is the part's `:ui` annotation: one key describes a
   component to the explorer, the gallery and an agent (`catalog`)."
  [name doc decl params & body]
  (when-not (string? doc) (throw (str "ui.catalog: defpart " name " needs a sentence saying what it is for")))
  (when-not (and (map? decl) (keyword? (:kind decl)))
    (throw (str "ui.catalog: defpart " name " needs a declaration map with a :kind")))
  (when (vector? (:facts decl)) (doseq [f (:facts decl)] (fact/check! f)))
  `(do
     (defn ~name ~doc ~params ~@body)
     (declare! (assoc (ui-of ~(str (BeamLisp.Env/current_ns)) '~name ~doc ~decl) :fn ~name))))

;; ── every state, enumerated ─────────────────────────────────────────

(defn- product
  "Every combination of one value per key: [{k v …} …], keys in sorted order."
  [m]
  (reduce (fn [acc k]
            (vec (apply concat (map (fn [row] (map (fn [v] (assoc row k v)) (get m k))) acc))))
          [{}] (sort-by name (keys m))))

(defn- subsets [xs]
  (reduce (fn [acc x] (vec (concat acc (map (fn [s] (conj s x)) acc)))) [#{}] xs))

(defn- label [params facts]
  (let [ps (map (fn [k] (name (get params k))) (sort-by name (keys params)))
        fs (map name (sort-by name facts))
        all (concat ps fs)]
    (if (empty? all) "rest" (join " · " all))))

(defn specimens
  "Every point of a part's parameter × fact space, as
   [{:state label :params {…} :facts #{…} :args [opts child …]}]. `limit`
   bounds the fact combinations to sets of at most that many facts (default 1:
   rest, plus each fact alone)."
  ([decl] (specimens decl 1))
  ([decl limit]
   (let [sample (get decl :sample ["Label"])
         sample-opts (if (map? (first sample)) (first sample) {})
         sample-body (if (map? (first sample)) (rest sample) sample)
         fact-sets (filter (fn [s] (<= (count s) limit)) (subsets (:facts decl)))]
     (vec (for [p (product (:params decl)) fs fact-sets]
            {:state (label p fs) :params p :facts fs
             :args (into [(merge sample-opts p {:facts (reduce (fn [m f] (assoc m f true)) {} fs)})]
                         sample-body)})))))

(defn specimen
  "The hiccup of one point of a part's space: its sample, with these
   parameters and these facts (a collection) holding. A pseudo-class fact
   (:hover, :focus, :pressed) is forced, so a state can be looked at without
   a pointer."
  [decl params facts]
  (let [sample (get decl :sample ["Label"])
        sample-opts (if (map? (first sample)) (first sample) {})
        sample-body (if (map? (first sample)) (rest sample) sample)
        held (reduce (fn [m f] (assoc m f true)) (get sample-opts :facts {}) facts)]
    (apply (:fn decl) (merge sample-opts params {:facts held}) sample-body)))

(defn describe "Look up a component by its qualified name." [id] (declaration (str id)))
(defn examples "Generate sample inputs for a declaration." [decl] (specimens decl))
(defn example "Render one example of a component." [decl params facts] (specimen decl params facts))
(defn entries "List all registered components in display order." [] (catalog))
