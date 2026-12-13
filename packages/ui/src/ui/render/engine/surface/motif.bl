;; Enchant Standard Library — Unified Interactive Surface Motif System (`ui.render.engine.surface.motif`).
;;
;; Co-locates:
;;   - Structure & `:look` Surface IR
;;   - Prop defaults & `:data-motif` tagging
;;   - Track D reactive `:init` state, `:on` pure reducers / Datom tx-data handlers
;;   - Pure time-travel event sessions (`create-session`, `dispatch`, `undo`, `redo`, `replay`)
;;   - Multi-target catalog introspection (`catalog-entry` -> CSS, Typst, TUI, QML)
(ns ui.render.engine.surface.motif
  (:require [ui.render.engine.surface :as surface]
            [ui.render.engine.surface.targets :as targets]))

(defonce registry (atom {}))

(defn attach-motif-attr [node id]
  (if (and (vector? node) (keyword? (first node)))
    (let [tag (first node)
          has-attrs? (map? (second node))
          attrs (if has-attrs? (second node) {})
          children (if has-attrs? (subvec node 2) (subvec node 1))
          attrs' (if (:data-motif attrs) attrs (assoc attrs :data-motif (name id)))]
      (into [tag attrs'] children))
    node))

(defn register-motif! [spec]
  (when-not (keyword? (:id spec))
    (throw (ex-info "Motif requires a keyword :id" {:spec spec})))
  (when-not (fn? (:render spec))
    (throw (ex-info "Motif requires a :render function" {:id (:id spec)})))
  (let [id (:id spec)
        defaults (or (:defaults spec) {})
        raw-render (:render spec)
        wrapped (fn [& [props]]
                  (let [merged (merge defaults (or props {}))]
                    (attach-motif-attr (raw-render merged) id)))
        normalized (merge {:category :general
                           :doc ""
                           :defaults defaults
                           :examples []
                           :behaviors []
                           :init nil
                           :on {}}
                          spec
                          {:render wrapped})]
    (swap! registry assoc id normalized)
    normalized))

(defn get-motif [id] (get @registry id))

(defn list-motifs [& [category]]
  (let [vals* (vals @registry)
        filtered (if category (filter #(= category (:category %)) vals*) vals*)]
    (vec (sort-by #(str (:id %)) filtered))))

(defn render-motif [id & [props]]
  (let [m (get-motif id)]
    (when-not m (throw (ex-info (str "Unknown motif: " id) {:id id})))
    ((:render m) (or props {}))))

;; ── Track D: Pure Reactive Event Sessions & Time-Travel Debugging ───────────

(defn- map-diff [before after]
  (let [ks (set (concat (keys before) (keys after)))]
    (reduce (fn [acc k]
              (let [v1 (get before k)
                    v2 (get after k)]
                (if (= v1 v2)
                  acc
                  (assoc acc k {:from v1 :to v2}))))
            {}
            ks)))

(defn create-session
  "Initialize a pure, time-travelable reactive session for a registered motif."
  [id & [props]]
  (let [m (get-motif id)]
    (when-not m (throw (ex-info (str "Unknown motif: " id) {:id id})))
    (let [merged (merge (:defaults m) (or props {}))
          init-spec (:init m)
          state0 (cond
                   (fn? init-spec) (init-spec merged)
                   (map? init-spec) (merge init-spec merged)
                   :else merged)]
      {:motif id
       :props merged
       :state state0
       :cursor 0
       :history [{:t 0 :event :init :payload nil :state state0 :diff {}}]})))

(defn dispatch
  "Apply a pure event `[event payload]` to a motif session.
   Truncates any future redo branch if currently time-traveled, records the
   state diff, and advances `:cursor`."
  [session event & [payload]]
  (let [m (get-motif (:motif session))
        handler (get-in m [:on event])]
    (if-not (fn? handler)
      (assoc session :last-error (str "Unhandled event " event " for " (:motif session)))
      (let [cur-state (:state session)
            res (handler cur-state payload)
            next-state (if (and (map? res) (contains? res :state)) (:state res) res)
            tx-data (when (and (map? res) (contains? res :tx)) (:tx res))
            diff (map-diff cur-state next-state)
            base-hist (subvec (:history session) 0 (inc (:cursor session)))
            next-t (count base-hist)
            entry {:t next-t :event event :payload payload :state next-state :diff diff :tx tx-data}]
        (-> session
            (dissoc :last-error)
            (assoc :state next-state
                   :cursor next-t
                   :last-tx tx-data
                   :history (conj base-hist entry)))))))

(defn jump-to
  "Time-travel to any snapshot index `idx` in `:history`."
  [session idx]
  (let [hist (:history session)
        clamped (max 0 (min idx (dec (count hist))))
        snap (nth hist clamped)]
    (assoc session :cursor clamped :state (:state snap))))

(defn undo [session]
  (jump-to session (dec (:cursor session))))

(defn redo [session]
  (jump-to session (inc (:cursor session))))

(defn render-session
  "Render the motif at the session's current time-travel state."
  [session]
  (render-motif (:motif session) (:state session)))

(defn replay
  "Deterministically replay a sequence of `[event payload]` tuples from initial props."
  [id props events]
  (let [s0 (create-session id props)
        final (reduce (fn [s ev]
                        (let [k (if (vector? ev) (first ev) ev)
                              p (when (vector? ev) (second ev))]
                          (dispatch s k p)))
                      s0
                      events)]
    (assoc final :rendered (render-session final))))

(defn catalog-entry [id]
  (when-let [m (get-motif id)]
    (let [look-spec (let [l (:look m)] (if (fn? l) (l (:defaults m)) l))
          emitted (when look-spec (targets/emit-all look-spec {:label (name id)}))]
      {:id (:id m) :doc (:doc m) :category (:category m)
       :defaults (:defaults m) :behaviors (:behaviors m)
       :events (vec (sort (keys (:on m))))
       :interactive? (boolean (seq (:on m)))
       :look look-spec :targets emitted
       :rendered-examples
       (mapv (fn [ex] {:label (:label ex) :props (:props ex)
                       :node (render-motif id (:props ex))})
             (:examples m))})))

(defmacro defmotif
  "Define a callable motif function AND register it in `ui.render.engine.surface.motif/registry`."
  [sym meta-map params & body]
  (let [id-expr (or (:id meta-map) (keyword "ec" (name sym)))]
    `(do
       (ui.render.engine.surface.motif/register-motif!
         (assoc ~meta-map
                :id ~id-expr
                :render (fn ~params ~@body)))
       (defn ~sym [& [props#]]
         (ui.render.engine.surface.motif/render-motif ~id-expr props#)))))
