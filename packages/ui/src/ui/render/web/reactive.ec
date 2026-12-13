(ns ^:native ui.render.web.reactive
  (:require [ec.data.views   :as dbsp]
            [ec.data.history  :as img]
            [ec.data.lens   :as lens]
            [ui.render :as ui-app]))

;; ============================================================================
;; ui.render.web.reactive — Unified Zero-JS WASM Live DBSP DOM + Browser Putback Server
;;
;; 100% pure Enchant (0 lines of Rust, 0 inline JS!). Built directly on top of
;; `ui.render`:
;;   - `GET /`         -> SSR Hiccup + Zero-JS `enchant-browser.wasm` + binary ETF `/__ec/ws`
;;   - `GET /snapshot` -> JSON snapshot `{:tx :fusions :totals}`
;;   - `POST /delta`   -> Commits row delta into `ui.render`, broadcasts binary ETF WS
;;                        to all connected browser tabs AND `:live/dbsp-patches` on `:topic`
;;   - `POST /putback` -> Validates lens invariant (`400`/`422`/`200`), commits & broadcasts!
;;   - `GET /as-of/:tx`-> Bitemporal historical state query
;; ============================================================================

(defn render-group-row
  "Render a single minimal DOM row fragment tagged with `data-ec-group`."
  [grp total]
  (str "<tr data-ec-group=\"" (name grp) "\"><td>" (name grp) "</td><td>" total "</td></tr>"))

(defn render-patches-html
  "Translate O(|delta|) DBSP patch frames into minimal HTML row fragments."
  [patches]
  (reduce (fn [acc p]
            (if (= (:op p) :group-sum-patch)
              (str acc (render-group-row (:group p) (:total p)))
              acc))
          ""
          patches))

(defn render-editable
  "Render a provenance-tagged editable DOM element bound to a named lens."
  [lens-key current-val]
  (str "<span data-ec-lens=\"" (name lens-key) "\" contenteditable=\"true\">"
       current-val
       "</span>"))

(defn render-page
  "Render full SSR HTML document wired to Zero-JS `enchant-browser.wasm` + `wasm_abi.js`."
  [title lenses snap]
  (let [rows  (reduce (fn [acc pair]
                        (str acc (render-group-row (first pair) (second pair))))
                      ""
                      (vec (:totals snap)))
        world (:world snap)
        edits (reduce (fn [acc pair]
                        (let [lk   (first pair)
                              spec (second pair)
                              cur  (or (get-in world [(:entity spec) (:attr spec)])
                                       (:default spec))]
                          (str acc (render-editable lk cur))))
                      ""
                      (vec lenses))]
    (ui-app/render-wasm-document
      title
      ""
      (str "<main data-ec-live-dom=\"1\">"
           "<section data-ec-lenses>" edits "</section>"
           "<table><tbody data-ec-rows>" rows "</tbody></table>"
           "</main>"))))

(defn- decode-allowlisted
  "Look up an incoming JSON string against an explicit finite allowlist map
   (guarantees zero dynamic keyword interning from untrusted wire input)."
  [allowlist raw fallback]
  (or (get allowlist raw) fallback))

(defn- live-dom-view [ctx]
  (let [world  (:world ctx)
        totals (or (:totals ctx) {})
        lmeta  (or (get-in world [:ec.live/meta :lenses]) [])
        title  (or (get-in world [:ec.live/meta :title]) "Enchant Live DOM")]
    [:main {:id "ec-live-dom" :data-ec-tx (str (:tx ctx))}
     [:h1 title]
     [:section {:data-ec-lenses "1"}
      (mapv (fn [entry]
              (let [lname (:name entry)
                    cur   (or (get-in world [(:entity entry) (:attr entry)])
                              (:default entry))]
                [:span {:key             (str "lens-" lname)
                        :data-ec-lens    lname
                        :contenteditable "true"}
                 (str cur)]))
            lmeta)]
     [:table
      [:tbody {:data-ec-rows "1"}
       (mapv (fn [pair]
               (let [gk (first pair)
                     tv (second pair)]
                 [:tr {:key (str "grp-" (name gk)) :data-ec-group (name gk)}
                  [:td (name gk)]
                  [:td (str tv)]]))
             (vec totals))]]
     [:input {:id "as-of-slider" :type "range" :data-ev-input "as-of"
              :min "1" :max (str (max 1 (:latest-tx ctx))) :value (str (:tx ctx))}]]))

(defn mount!
  "Mount a unified Zero-JS WASM Live DBSP DOM + browser putback app on `ui.render`.
   `opts` keys:
     :host          (default \"127.0.0.1\")
     :port          (default 0)
     :title         (default \"Enchant Live DOM\")
     :topic         pubsub topic string (default \"live-dom:default\")
     :stages        vector of `ec.data.views` stage maps
     :group-allow   finite map of wire string -> keyword (e.g. {\"eu\" :eu \"us\" :us})
     :group-default fallback keyword (default :other)
     :lenses        finite map of wire string -> {:key kw :entity eid :attr attr
                                                  :default v :get fn :put fn :valid? fn}"
  [opts]
  (let [host      (or (:host opts) "127.0.0.1")
        port      (or (:port opts) 0)
        title     (or (:title opts) "Enchant Live DOM")
        topic     (or (:topic opts) "live-dom:default")
        stages    (or (:stages opts) [])
        g-allow   (or (:group-allow opts) {})
        g-default (or (:group-default opts) :other)
        lenses    (or (:lenses opts) {})
        fusions   (:fusions (dbsp/compile-view stages))
        lmeta     (mapv (fn [pair]
                          (let [lname (first pair)
                                spec  (second pair)]
                            {:name    lname
                             :entity  (:entity spec)
                             :attr    (:attr spec)
                             :default (:default spec)}))
                        (vec lenses))
        app-ref   (atom nil)
        view-fn   (fn [ctx]
                    (let [w2 (assoc (:world ctx) :ec.live/meta {:title title :lenses lmeta})]
                      (live-dom-view (assoc ctx :world w2))))
        ui-app
        (ui-app/mount!
          {:host        host
           :port        port
           :title       title
           :topic       (str topic ":ws")
           :dbsp-plan   stages
           :lenses      lenses
           :view        live-dom-view
           :client-vars [[:live-dom-view live-dom-view]]
           :http
           (fn [conn path]
             (let [method (:method conn)
                   a      @app-ref]
               (cond
                 (and (= method "GET") (= path "/") a)
                 (let [snap (ui-app/snapshot a)
                       html (ec.html/render (view-fn snap))]
                   {:status    200
                    :headers   {"content-type" "text/html; charset=utf-8"}
                    :resp-body (ui-app/render-wasm-document title "" html)})

                 (and (= method "GET") (= path "/snapshot") a)
                 (let [snap (ui-app/snapshot a)]
                   {:status    200
                    :resp-body (ec.data.codec.json/encode {:tx      (:tx snap)
                                                :fusions fusions
                                                :totals  (:totals snap)})})

                 (and (= method "POST") (= path "/delta") a)
                 (let [body  (ec.data.codec.json/decode (:body conn))
                       grp   (decode-allowlisted g-allow (get body "group") g-default)
                       row   {:id    (get body "id")
                              :group grp
                              :amt   (or (get body "amt") 0)
                              :void? (or (get body "void") false)}
                       w     (or (get body "weight") 1)
                       eid   (or (:id row) :row/anon)
                       op-kw (if (> w 0) :add :retract)
                       txr   (ui-app/transact! a [[op-kw eid :row row]])
                       tots  (or (:totals txr) {})
                       gtot  (get tots grp)
                       patch (if (some? gtot)
                               [{:op :group-sum-patch :group grp :total gtot}]
                               [])
                       html  (render-patches-html patch)]
                   (when (not (empty? patch))
                     (ec.pubsub/broadcast topic {:op :live/dbsp-patches :tx (:tx txr) :patches patch}))
                   {:status    200
                    :resp-body (ec.data.codec.json/encode {:tx        (:tx txr)
                                                :dom_patch html})})

                 (and (= method "POST") (= path "/putback") a)
                 (let [body (ec.data.codec.json/decode (:body conn))
                       spec (get lenses (get body "lens"))]
                   (if (nil? spec)
                     {:status    400
                      :resp-body (ec.data.codec.json/encode {:ok false :error "unknown-lens"})}
                     (let [new-v (get body "value")
                           snap  (ui-app/snapshot a)
                           res   (lens/apply-lens-spec spec (:world snap) new-v)]
                       (if (not (:ok res))
                         {:status    422
                          :resp-body (ec.data.codec.json/encode {:ok false :error "invariant-violation"})}
                         (let [txr (ui-app/transact! a (:tx res))]
                           (ec.pubsub/broadcast topic {:op :live/putback-committed :tx (:tx txr) :datoms (:tx res)})
                           {:status    200
                            :resp-body (ec.data.codec.json/encode {:ok    true
                                                        :tx    (:tx txr)
                                                        :value new-v})})))))

                 (and (= method "GET") (ec.str/starts-with? path "/as-of/") a)
                 (let [raw-tx (ec.str/subs path 7 (count path))
                       parsed (ec.str/parse-int raw-tx)
                       tx-id  (if (and parsed (first parsed)) (first parsed) 0)
                       res    (ui-app/as-of a tx-id)
                       w      (:world res)]
                   {:status    200
                    :resp-body (ec.data.codec.json/encode {:tx       tx-id
                                                :entities (count w)})})

                 :else nil)))})]
    (reset! app-ref ui-app)
    (assoc ui-app :app ui-app :topic topic)))

(defn stop!
  "Gracefully shut down the unified `ui.render` Live DOM server."
  [app]
  (ui-app/stop! (or (:app app) app)))
