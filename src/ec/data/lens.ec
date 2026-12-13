(ns ec.data.lens)

;; ============================================================================
;; ec.data.lens — Unified Bidirectional Lenses (Editable UI Putback + Cambria
;;           Live-Schema Migration Lenses)
;;
;; 100% pure Enchant (0 lines of Rust). Works identically on Native and inside
;; `enchant-browser.wasm`!
;; ============================================================================

(defn make-lens
  "Construct a reusable bidirectional lens `{:get f :put g :valid? p}`."
  ([get-fn put-fn] (make-lens get-fn put-fn (fn [_] true)))
  ([get-fn put-fn valid-fn]
   {:get    (or get-fn identity)
    :put    (or put-fn identity)
    :valid? (or valid-fn (fn [_] true))}))

(defn project-editable
  "Project a source entity attribute through `forward-fn` while retaining
   exact provenance `{:e :a :backward :valid?}` for direct UI putback."
  [entity attr forward-fn backward-fn valid-fn]
  {:value      (forward-fn (get entity attr))
   :provenance {:e        (:db/id entity)
                :a        attr
                :backward (or backward-fn identity)
                :valid?   (or valid-fn (fn [_] true))}})

(defn putback
  "Convert a user edit to a projected view back into a minimal, invariant-checked
   bitemporal Datom transaction `[[:add e a v']]`."
  [projected new-val]
  (let [p      (:provenance projected)
        valid? (:valid? p)]
    (if (and valid? (not (valid? new-val)))
      {:ok false :error :invariant-violation :value new-val}
      {:ok true
       :tx [[:add (:e p) (:a p) ((:backward p) new-val)]]})))

(defn apply-lens-spec
  "Evaluate a declarative UI lens spec `{:entity e :attr a :get f :put g :valid? p}`
   against `world` and incoming user edit `new-val`."
  [spec world new-val]
  (let [eid  (:entity spec)
        attr (:attr spec)
        cur  (or (get-in world [eid attr]) (:default spec))
        proj (project-editable {:db/id eid attr cur}
                               attr
                               (or (:get spec) identity)
                               (or (:put spec) identity)
                               (or (:valid? spec) (fn [_] true)))]
    (putback proj new-val)))

;; ── Cambria Bidirectional Schema / Live-Upgrade Migration Lenses ────────────

(defn make-migration-lens
  "Construct a Cambria bidirectional state migration lens between v1 <-> v2."
  [v1->v2 v2->v1 inv-v2?]
  {:forward  v1->v2
   :backward v2->v1
   :inv-v2?  (or inv-v2? (fn [_] true))})

(defn migrate-forward [lens state-v1]
  ((:forward lens) state-v1))

(defn migrate-backward [lens state-v2]
  ((:backward lens) state-v2))

(defn verify-roundtrip
  "Verify both Cambria lens laws across `samples`:
     1. Invariant preservation: `(inv-v2? (forward s))` is truthy
     2. Round-trip fidelity:    `(= (backward (forward s)) s)`"
  [lens samples]
  (reduce (fn [acc s]
            (let [s2     (migrate-forward lens s)
                  inv-ok (boolean ((:inv-v2? lens) s2))
                  back   (migrate-backward lens s2)
                  rt-ok  (= back s)]
              (if (and inv-ok rt-ok)
                (update acc :passed inc)
                (-> acc
                    (assoc :ok false)
                    (update :failures conj {:sample s :v2 s2 :back back :inv-ok inv-ok :rt-ok rt-ok})))))
          {:ok true :checked (count samples) :passed 0 :failures []}
          samples))
