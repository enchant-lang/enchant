(ns ^:native live.epistemic
  "Epistemic DBSP + Moldable LiveView Bridge (Web / TUI / Dev Pin Fusion).

   Connects `datom.change.dbsp.epistemic` & `datom.inspect` directly into
   `live.reactive-view` (O(Δ) keyed row patching) and `ui.render.web` (portable
   Loom Hiccup -> browser HTML) with:
     1. Honest uncertainty rendering: `:present` rows AND `:unknown` rows with
        user-facing badges ('Source stale — refreshing', etc.).
     2. Opt-out Dev Tools & Dev Pin causal tagging (`data-ec-view`, `data-ec-row`,
        `data-ec-basis`, `data-ec-epistemic`) enabled by default in dev and
        strictly inert in production (`EC_ENV=production|prod`, `EC_DEVTOOLS=0`,
        or `:devtools? false`).
     3. Live Moldable Causal Inspector Drawer driven by closed-vocabulary intents:
          [:intent :inspect/nav {:axis :present|:unknown :row row}]
          [:intent :inspect/pop {}]
          [:intent :inspect/tab {:view :provenance|:coverage|:plan|:table|...}]
          [:intent :inspect/scrub {:as-of tx}]
          [:intent :inspect/act {:action [:reconcile-outbox! ...]}]
          [:intent :inspect/pin-bundle {}]
          [:intent :inspect/close {}]
     4. Consistent session-floor WebSocket frames (`:snapshot`, `:patch`, `:noop`
        on reconnect) with zero stale HTML and zero lost transitions."
  (:require [clojure.datafy :as datafy]
            [clojure.string :as str]
            [datom.change.dbsp.compiler :as dbsp]
            [datom.change.dbsp.epistemic :as epi]
            [datom.inspect :as dinspect]
            [datom.world :as world]
            [live.reactive-view :as rview]
            [ui.render.web :as web]))

;; ── Opt-out Devtools & Dev Pin Gate ─────────────────────────────────────────

(defn- env-get [k]
  (try (ec.sys/env k) (catch _ nil)))

(defn prod-env?
  "True when running in a production / release environment where devtools are
   strictly inert by default."
  []
  (let [e (or (env-get "EC_ENV") (env-get "BL_ENV") "")
        img (or (env-get "BEAM_LISP_IMAGE") (env-get "ENCHANT_IMAGE") "")]
    (or (= "production" e) (= "prod" e) (= "release" img))))

(defn devtools-enabled?
  "Opt-out devtools gate: true by default in development unless explicitly
   disabled via `:devtools? false`, `EC_DEVTOOLS=0`, or production/release env."
  [opts]
  (and (not (prod-env?))
       (not= "0" (env-get "EC_DEVTOOLS"))
       (not= false (:devtools? opts))))

(defn dev-pin-enabled?
  "Opt-out Dev Pin causal attribution gate: true by default in development
   unless explicitly disabled via `:dev-pin? false`, `EC_DEV_PIN=0`,
   `BL_DEV_PIN=0`, `:devtools? false`, or production/release env."
  [opts]
  (and (devtools-enabled? opts)
       (not= "0" (env-get "EC_DEV_PIN"))
       (not= "0" (env-get "BL_DEV_PIN"))
       (not= false (:dev-pin? opts))))

;; ── Epistemic UI badges & wire frames (identical shape to `rig.mesh.ops`) ───

(def reason->badge epi/reason->badge)

(defn- format-unknowns [unknown-map]
  (epi/format-unknown-entries unknown-map))

(defn snapshot-frame
  "Build a consistent full UI snapshot frame for Epistemic DBSP view `eview`."
  [view-id eview]
  {:op :snapshot
   :view-id view-id
   :basis-t (:basis eview)
   :session-floor (:basis eview)
   :view-status (:view-status eview)
   :present (vec (sort-by pr-str (:present-rows eview)))
   :unknown (format-unknowns (:unknown-rows eview))
   :present-count (count (:present-rows eview))
   :unknown-count (count (:unknown-rows eview))})

(defn patch-frame
  "Build a minimal incremental UI patch frame from the latest transition of `eview`."
  [view-id eview]
  (let [nu-map (select-keys (:unknown-rows eview) (:newly-unknown eview))]
    {:op :patch
     :view-id view-id
     :basis-t (:basis eview)
     :session-floor (:basis eview)
     :view-status (:view-status eview)
     :added-present (vec (sort-by pr-str (:newly-present eview)))
     :added-unknown (format-unknowns nu-map)
     :removed (vec (sort-by pr-str (:newly-absent eview)))
     :present-count (count (:present-rows eview))
     :unknown-count (count (:unknown-rows eview))}))

(defn reconnect-frame
  "Build the session-floor catch-up frame for a reconnecting client at `client-basis`."
  [view-id eview client-basis]
  (if (and (int? client-basis) (= client-basis (:basis eview)))
    {:op :noop :view-id view-id :basis-t (:basis eview) :view-status (:view-status eview)}
    (assoc (snapshot-frame view-id eview) :reconnected? true :prior-basis client-basis)))

;; ── Portable Loom Hiccup Rendering + Moldable Drawer ────────────────────────

(defn- default-row-hiccup
  [view-id basis dev-pin? devtools? code-meta entry]
  (let [row (:row entry)
        st (:state entry)
        ghost (:ghost entry)
        badge (:badge entry)
        row-key (str (name view-id) ":" (name (or ghost st)) ":" (pr-str row))
        src-str (when code-meta (str (:file code-meta) ":" (:line code-meta)))
        prf-str (when code-meta
                  (str (name (or (:proof-status code-meta) :unchecked))
                       (when (:heap-bound-bytes code-meta) (str " · AARA ≤ " (:heap-bound-bytes code-meta) "B"))))
        attrs (cond-> {:key row-key
                       :gap :related
                       :pad 6
                       :rounded true
                       :surface (if (or (= st :unknown) ghost) :sunken :base)}
                ghost (assoc :data-ec-ghost (name ghost))
                dev-pin?
                (cond->
                  true (assoc :data-ec-view (name view-id)
                              :data-ec-row (pr-str row)
                              :data-ec-basis (str basis)
                              :data-ec-epistemic (name st))
                  src-str (assoc :data-ec-source src-str)
                  prf-str (assoc :data-ec-proof prf-str))
                (and dev-pin? (= st :unknown))
                (assoc :data-ec-reasons (pr-str (:reasons entry)))
                devtools?
                (assoc :on-click [:intent :inspect/nav {:axis (if (= st :unknown) :unknown :present) :row row}]))]
    (into [:row attrs]
          (concat
            (when ghost
              [[:badge {:key "ghost-pill" :pill true
                        :tone (case ghost :added :ok :removed :error :unknown :warn :accent)}
                (case ghost
                  :added "+ WOULD ADD"
                  :removed "− WOULD RETRACT"
                  :unknown "? WOULD DEGRADE"
                  :principal-only "ROLE DIFF"
                  (name ghost))]])
            (vec (map-indexed (fn [i cell]
                                [:text {:key (str "c-" i) :type :mono}
                                 (if (string? cell) cell (pr-str cell))])
                              row))
            (when (= st :unknown)
              [[:badge {:key "badge" :pill true :tone :warn} badge]])))))

(defn- render-sandbox-banner [blast]
  (when blast
    (let [s (:summary blast)]
      [:stack {:key "ec-sandbox-banner"
               :data-ec-sandbox-banner "1"
               :gap :tight
               :pad :related
               :rounded true}
       [:row {:gap :related :justify :between}
        [:row {:gap :tight}
         [:badge {:pill true :tone :accent} "SPECULATIVE $SANDBOX"]
         [:text {:type :small} (str (:label blast) " · $shared untouched")]]
        [:row {:gap :tight}
         [:text {:type :mono :ink :ok} (str "+" (:total-added s))]
         [:text {:type :mono :ink :error} (str "−" (:total-removed s))]
         [:text {:type :mono :ink :warn} (str "?" (:total-degraded s))]
         [:text {:type :mono :ink :accent} (str "⚡" (:blocked-effects s) " blocked")]
         [:button {:on-click [:intent :world/commit {}]} "Commit (Fenced)"]
         [:button {:on-click [:intent :world/freeze-test {}]} "Freeze .ec Test"]
         [:button {:on-click [:intent :world/discard {}]} "Discard"]]]
       (when (seq (:blocked-side-effects blast))
         (into [:stack {:key "ec-blocked-tray" :data-ec-blocked-tray "1" :gap 2 :pad :tight :rounded true}
                [:text {:type :caption :ink :warn} "SIMULATED SIDE EFFECTS (HELD IN $SANDBOX — ZERO REAL EFFECTS FIRED)"]]
               (mapv (fn [eff]
                       [:row {:gap :related}
                        [:badge {:pill true :tone :warn} (name (:rule-id eff))]
                        [:text {:type :mono} (:summary eff)]])
                     (:blocked-side-effects blast))))])))

(defn- render-moldable-drawer
  "Render the opt-out Moldable Causal Inspector Drawer from an active `stream-datafy`."
  [stream active-tab view-id]
  (when stream
    (let [cols (:columns stream)
          cur (last cols)
          cur-val (:value cur)
          tabs (or (:views cur) [:summary])
          tab (if (some #{active-tab} tabs) active-tab (first tabs))
          rendered (dinspect/render-view cur-val tab (:ctx stream))
          actions (or (:mesh/actions cur-val) (:actions rendered) [])]
      [:stack {:key "ec-moldable-drawer"
               :data-ec-inspector-drawer "1"
               :gap :tight
               :pad :group
               :surface :sunken
               :rounded true}
       ;; Header + Miller-column breadcrumb trail
       [:row {:gap :related :justify :between}
        [:text {:type :caption :ink :accent}
         (str "Moldable Inspector • " (str/join " › " (map :label cols)))]
        [:row {:gap :tight}
         (when (> (count cols) 1)
           [:button {:on-click [:intent :inspect/pop {}]} "Back"])
         [:button {:on-click [:intent :inspect/pin-bundle {}]} "Pin Causal Bundle"]
         [:button {:on-click [:intent :inspect/close {}]} "Close"]]]
       ;; Contextual Moldable View tabs
       (into [:row {:gap :tight}]
             (mapv (fn [t]
                     [:button {:key (str "tab-" (name t))
                               :pill true
                               :tone (if (= t tab) :accent :muted)
                               :on-click [:intent :inspect/tab {:view t}]}
                      (if (namespace t) (str (namespace t) "/" (name t)) (name t))])
                   tabs))
       ;; Active view Loom Hiccup body
       (or (:hiccup rendered)
           [:text {:type :mono} (pr-str (dissoc rendered :hiccup))])
       ;; Closed-vocabulary declarative `:mesh/actions`
       (when (seq actions)
         (into [:row {:gap :tight}]
               (mapv (fn [act]
                       [:button {:key (str "act-" (pr-str act))
                                 :on-click [:intent :inspect/act {:action act}]}
                        (pr-str act)])
                     actions)))])))

(defn project-epistemic-view
  "Incrementally project Epistemic DBSP view `eview` into:
     - O(Δ) keyed row list via `live.reactive-view/diff-update`
     - Honest `:unknown` badges + opt-out Dev Pin causal DOM attributes
     - Opt-out Moldable Causal Inspector Drawer
     - Portable Loom Hiccup `:tree` + Web-ready normalized `:web-tree`"
  ([view-id eview] (project-epistemic-view view-id eview {}))
  ([view-id eview opts]
   (let [devtools? (devtools-enabled? opts)
         dev-pin? (dev-pin-enabled? opts)
         basis (:basis eview)
         status (:view-status eview)
         blast (:blast opts)
         vd (when blast (get-in blast [:views view-id]))
         added-set (set (or (:added-present vd) []))
         removed-set (set (or (:removed-present vd) []))
         new-unk-map (into {} (map (fn [u] [(:row u) u]) (or (:newly-unknown vd) [])))
         pdiff (:principal-diff opts)
         only-a-set (set (or (:only-a pdiff) []))
         code-meta (get (:code-meta opts) view-id)
         present-items (mapv (fn [r]
                               (let [g (cond
                                         (contains? new-unk-map r) :unknown
                                         (contains? removed-set r) :removed
                                         (contains? only-a-set r) :principal-only
                                         :else nil)
                                     uinfo (get new-unk-map r)]
                                 (cond-> {:key [:p r] :ver [basis :present g r]
                                          :state (if uinfo :unknown :present)
                                          :ghost g :row r}
                                   uinfo (assoc :reasons (:reasons uinfo) :badge (:badge uinfo)))))
                             (sort-by pr-str (:present-rows eview)))
         ghost-added-items (mapv (fn [r] {:key [:ga r] :ver [basis :ghost-add r]
                                          :state :present :ghost :added :row r})
                                 (sort-by pr-str added-set))
         unknown-items (mapv (fn [u] {:key [:u (:row u)] :ver [basis :unknown (:row u) (:reasons u)]
                                      :state :unknown :row (:row u) :reasons (:reasons u)
                                      :attrs (:attrs u) :badge (:badge u)})
                             (format-unknowns (:unknown-rows eview)))
         items (-> [] (into ghost-added-items) (into present-items) (into unknown-items))
         row-fn (or (:row-render opts)
                    (fn [entry] (default-row-hiccup view-id basis dev-pin? devtools? code-meta entry)))
         rv (rview/diff-update (:reactive opts)
                               items
                               :key
                               :ver
                               row-fn
                               :stack
                               {:key (str "epistemic-rows-" (name view-id)) :gap 2})
         banner (when (and devtools? blast) (render-sandbox-banner blast))
         drawer (when devtools?
                  (render-moldable-drawer (:inspect-stream opts) (:active-tab opts) view-id))
         tree [:stack {:key (str "epistemic-view-" (name view-id))
                       :data-ec-epistemic-root (name view-id)
                       :data-ec-basis (str basis)
                       :data-ec-status (name status)
                       :gap :related
                       :pad :group}
               banner
               [:row {:gap :related :justify :between}
                [:text {:type :title} (or (:title opts) (name view-id))]
                [:row {:gap :tight}
                 [:badge {:pill true :tone (case status :complete :ok :partially-degraded :warn :error)}
                  (str (name status) " • t=" basis)]
                 [:text {:type :small :ink :muted}
                  (str (count present-items) " present / " (count unknown-items) " unknown")]
                 (when devtools?
                   [:button {:on-click [:intent :inspect/open {}]} "Inspect"])]]
               (:tree rv)
               drawer]
         web-tree (web/compile-tree tree)]
     {:view-id view-id
      :basis-t basis
      :view-status status
      :devtools? devtools?
      :dev-pin? dev-pin?
      :reactive rv
      :dom-ops (:ops rv)
      :rendered-rows (:rendered rv)
      :reused-rows (:reused rv)
      :tree tree
      :web-tree web-tree})))

;; ── Full LiveView Socket Lifecycle for Epistemic + Moldable Views ───────────

(defn mount-socket
  "Mount a live Epistemic + Moldable LiveView socket state for `view-id` and `eview`.
   `opts`: `{:db db :conn conn :title str :devtools? bool :dev-pin? bool :action-fn fn}`."
  ([view-id eview] (mount-socket view-id eview {}))
  ([view-id eview opts]
   (let [proj (project-epistemic-view view-id eview opts)
         frame (assoc (snapshot-frame view-id eview)
                      :dom-ops (:dom-ops proj)
                      :devtools? (:devtools? proj)
                      :dev-pin? (:dev-pin? proj))]
     {:view-id view-id
      :eview eview
      :opts opts
      :projection proj
      :inspect-stream nil
      :active-tab :summary
      :last-pin-bundle nil
      :last-frame frame})))

(defn step-socket
  "Advance a mounted Epistemic LiveView socket with updated `next-eview` (and optional
   updated `:db`), computing O(Δ) DOM ops AND refreshing any open Moldable Inspector!"
  ([sock next-eview] (step-socket sock next-eview {}))
  ([sock next-eview ctx-updates]
   (let [opts2 (merge (:opts sock) ctx-updates)
         stream2 (when-let [st (:inspect-stream sock)]
                   (dinspect/stream-update-ctx st (assoc opts2 :eview next-eview)))
         proj (project-epistemic-view (:view-id sock) next-eview
                                      (assoc opts2
                                             :reactive (:reactive (:projection sock))
                                             :inspect-stream stream2
                                             :active-tab (:active-tab sock)))
         frame (assoc (patch-frame (:view-id sock) next-eview)
                      :dom-ops (:dom-ops proj)
                      :rendered-rows (:rendered-rows proj)
                      :reused-rows (:reused-rows proj))]
     (assoc sock
            :eview next-eview
            :opts opts2
            :projection proj
            :inspect-stream stream2
            :last-frame frame))))

(defn reconnect-socket
  "Produce the reconnect catch-up frame for a client reattaching at `client-basis`."
  [sock client-basis]
  (reconnect-frame (:view-id sock) (:eview sock) client-basis))

(defn handle-intent
  "Handle a closed-vocabulary Moldable Inspector intent `[:intent op payload]` on
   a mounted Epistemic LiveView socket. Strictly refuses inspector intents when
   devtools are opted out or in production."
  [sock intent]
  (if-not (devtools-enabled? (:opts sock))
    (assoc sock :last-outcome {:status :denied :reason :devtools-disabled})
    (let [[_ op payload] intent
          opts (:opts sock)
          eview (:eview sock)
          ctx (assoc opts :eview eview)
          ensure-stream (fn []
                          (or (:inspect-stream sock)
                              (dinspect/open-stream (fn [c] (:eview c)) ctx)))]
      (case op
        :inspect/open
        (let [st (ensure-stream)
              proj (project-epistemic-view (:view-id sock) eview
                                           (assoc opts :reactive (:reactive (:projection sock))
                                                  :inspect-stream st :active-tab :summary))]
          (assoc sock :inspect-stream st :active-tab :summary :projection proj
                 :last-outcome {:status :ok :op op}))

        :inspect/nav
        (let [st0 (ensure-stream)
              nav-key (if (:axis payload)
                        [(:axis payload) (:row payload)]
                        (:key payload))
              st1 (dinspect/stream-nav st0 nav-key (:val payload) (or (:label payload) (pr-str nav-key)))
              proj (project-epistemic-view (:view-id sock) eview
                                           (assoc opts :reactive (:reactive (:projection sock))
                                                  :inspect-stream st1 :active-tab :summary))]
          (assoc sock :inspect-stream st1 :active-tab :summary :projection proj
                 :last-outcome {:status :ok :op op :depth (count (:columns st1))}))

        :inspect/pop
        (let [st1 (when-let [st (:inspect-stream sock)] (dinspect/stream-pop st))
              proj (project-epistemic-view (:view-id sock) eview
                                           (assoc opts :reactive (:reactive (:projection sock))
                                                  :inspect-stream st1 :active-tab :summary))]
          (assoc sock :inspect-stream st1 :active-tab :summary :projection proj
                 :last-outcome {:status :ok :op op}))

        :inspect/tab
        (let [tab (:view payload)
              st (ensure-stream)
              proj (project-epistemic-view (:view-id sock) eview
                                           (assoc opts :reactive (:reactive (:projection sock))
                                                  :inspect-stream st :active-tab tab))]
          (assoc sock :inspect-stream st :active-tab tab :projection proj
                 :last-outcome {:status :ok :op op :view tab}))

        :inspect/scrub
        (let [st0 (ensure-stream)
              st1 (dinspect/stream-scrub st0 (:as-of payload))
              proj (project-epistemic-view (:view-id sock) eview
                                           (assoc opts :reactive (:reactive (:projection sock))
                                                  :inspect-stream st1 :active-tab (:active-tab sock)))]
          (assoc sock :inspect-stream st1 :projection proj
                 :last-outcome {:status :ok :op op :as-of (:as-of payload)}))

        :inspect/act
        (if-let [afn (:action-fn opts)]
          (let [res (afn (:action payload))]
            (assoc sock :last-outcome {:status :ok :op op :result res}))
          (assoc sock :last-outcome {:status :denied :reason :no-action-handler}))

        :inspect/pin-bundle
        (let [st (:inspect-stream sock)
              cur (when st (:value (last (:columns st))))
              bundle {:kind :dev-pin/causal-bundle
                      :view-id (:view-id sock)
                      :basis-t (:basis eview)
                      :view-status (:view-status eview)
                      :breadcrumb (when st (mapv :label (:columns st)))
                      :as-of (when st (:as-of st))
                      :target (if (map? cur) (dissoc cur :hiccup) cur)}]
          (assoc sock :last-pin-bundle bundle
                 :last-outcome {:status :ok :op op :bundle bundle}))

        :inspect/close
        (let [proj (project-epistemic-view (:view-id sock) eview
                                           (assoc opts :reactive (:reactive (:projection sock))
                                                  :inspect-stream nil :active-tab :summary))]
          (assoc sock :inspect-stream nil :projection proj
                 :last-outcome {:status :ok :op op}))

        :world/speculate
        (let [wctx {:db (:db opts)
                    :views (or (:views opts) {(:view-id sock) eview})
                    :now (or (:now opts) (:now eview) 0)
                    :lenses (:lenses opts)
                    :outbox-rules (:outbox-rules opts)
                    :code-meta (:code-meta opts)}
              blast (world/speculate wctx payload)
              proj (project-epistemic-view (:view-id sock) eview
                                           (assoc opts :reactive (:reactive (:projection sock))
                                                  :blast blast :inspect-stream (:inspect-stream sock)
                                                  :active-tab (:active-tab sock)))]
          (assoc sock :blast blast :projection proj
                 :last-outcome {:status :ok :op op :summary (:summary blast)}))

        :world/commit
        (if-let [blast (:blast sock)]
          (if-let [conn (:conn opts)]
            (let [res (world/commit-speculation! conn blast)]
              (assoc sock :blast (when-not (:ok res) blast)
                     :last-outcome {:status (if (:ok res) :ok :denied) :op op :result res}))
            (assoc sock :last-outcome {:status :denied :reason :no-conn}))
          (assoc sock :last-outcome {:status :denied :reason :no-active-speculation}))

        :world/freeze-test
        (if-let [blast (:blast sock)]
          (let [src (world/freeze-as-test blast payload)]
            (assoc sock :last-frozen-test src
                   :last-outcome {:status :ok :op op :source src}))
          (assoc sock :last-outcome {:status :denied :reason :no-active-speculation}))

        :world/discard
        (let [proj (project-epistemic-view (:view-id sock) eview
                                           (assoc opts :reactive (:reactive (:projection sock))
                                                  :blast nil :principal-diff nil
                                                  :inspect-stream (:inspect-stream sock)
                                                  :active-tab (:active-tab sock)))]
          (assoc sock :blast nil :principal-diff nil :projection proj
                 :last-outcome {:status :ok :op op}))

        (assoc sock :last-outcome {:status :denied :reason :unknown-intent})))))
