(ns ^:native enchant.dashboard.training
  (:require [ec.compute.gpu.diff :as gdiff]
            [ec.data.lens     :as lens]
            [ui.render   :as ui-app]))

;; ============================================================================
;; enchant.dashboard.training — Unified Zero-JS WASM Live GPU Training Dashboard!
;;
;; 100% pure Enchant (0 lines of Rust, 0 `:client-src` string duplication!):
;;   - Built directly on `ui.render` with single-source auto-serialized view & lenses
;;   - Streams compact checkpoint datoms over binary ETF WebSockets to `enchant-browser.wasm`
;;   - Preserves `/step`, `/putback`, `/as-of/:tx` HTTP routes for both browser & CLI steering
;; ============================================================================

(defn- render-checkpoint-row [epoch scale bias lr]
  (str "<tr data-ec-epoch=\"" epoch "\"><td>" epoch "</td><td>" scale "</td><td>" bias "</td><td>" lr "</td></tr>"))

(def wasm-train-lenses
  {"learning-rate" {:entity  :train/state
                    :attr    :lr
                    :default 0.15
                    :valid?  (fn [v] (and (number? v) (>= v 0.001) (<= v 2.0)))}})

(defn wasm-train-view [ctx]
  (let [ts (get (:world ctx) :train/state)
        ep (or (:epoch ts) 0)
        sc (or (:scale ts) 0.5)
        bi (or (:bias ts) 0.0)
        lr (or (:lr ts) 0.15)]
    [:main {:id "train-board" :data-ec-tx (str (:tx ctx))}
     [:h1 "Enchant Dual-Silicon Live GPU Lab"]
     [:div {:id "metrics"}
      (str "epoch=" ep " scale=" sc " bias=" bi " lr=" lr " tx=" (:tx ctx))]
     [:label "LR: "
      [:input {:id "lr-input" :data-ec-lens "learning-rate" :value (str lr)}]]
     [:input {:id "as-of-slider" :type "range" :data-ev-input "as-of"
              :min "1" :max (str (max 1 (:latest-tx ctx))) :value (str (:tx ctx))}]]))

(defn- run-step-on-app! [app pkg xs ys steps]
  (let [snap (ui-app/snapshot app)
        ts   (get (:world snap) :train/state)
        lr   (double (or (:lr ts) 0.15))
        sc0  (double (or (:scale ts) 0.5))
        bi0  (double (or (:bias ts) 0.0))
        ep0  (or (:epoch ts) 0)
        res  (gdiff/train-gpu-graph! pkg xs ys
                                     {:init-scale sc0 :init-bias bi0 :lr lr :steps steps})
        ep   (+ ep0 steps)
        sc   (:scale res)
        bi   (:bias res)
        txr  (ui-app/transact! app [[:add :train/state :epoch ep]
                                    [:add :train/state :scale sc]
                                    [:add :train/state :bias  bi]
                                    [:add :train/state :lr    lr]])]
    {:tx        (:tx txr)
     :epoch     ep
     :scale     sc
     :bias      bi
     :lr        lr
     :graph-us  (:graph-us res)
     :gpu?      (:gpu? res)
     :dom-patch (render-checkpoint-row ep sc bi lr)}))

(defn mount-wasm-board!
  "Mount the unified Zero-JS Isomorphic WASM Live GPU Training Board directly on `ui.render`.
   Zero duplicated `:client-src` string! Supports BOTH binary ETF WebSocket steering
   in `enchant-browser.wasm` AND `/step`, `/putback`, `/as-of/:tx` HTTP steering."
  [opts]
  (let [title   (or (:title opts) "Enchant Dual-Silicon Live GPU Lab")
        init-lr (double (or (:init-lr opts) 0.15))
        init-sc (double (or (:init-scale opts) 0.5))
        init-bi (double (or (:init-bias opts) 0.0))
        ast     (or (:ast opts) [:+ [:* [:+ [:* :x :x] [:* :x 2.0]] :scale] :bias])
        pkg     (gdiff/compile-differentiable-kernel ast 64)
        xs      (or (:xs opts) (mapv (fn [i] (/ (double i) 256.0)) (range 256)))
        ys      (or (:ys opts) (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) xs))
        app-ref (atom nil)
        app     (ui-app/mount!
                  {:title       title
                   :seed-datoms [[:add :train/state :epoch 0]
                                 [:add :train/state :lr    init-lr]
                                 [:add :train/state :scale init-sc]
                                 [:add :train/state :bias  init-bi]]
                   :lenses      wasm-train-lenses
                   :view        wasm-train-view
                   :http
                   (fn [conn p]
                     (let [m (:method conn)
                           a @app-ref]
                       (cond
                         (and (= m "POST") (= p "/step") a)
                         (let [body  (ec.data.codec.json/decode (:body conn))
                               steps (or (get body "steps") 10)
                               rep   (run-step-on-app! a pkg xs ys steps)]
                           {:status 200 :resp-body (ec.data.codec.json/encode rep)})

                         (and (= m "POST") (= p "/putback") a)
                         (let [body   (ec.data.codec.json/decode (:body conn))
                               new-lr (double (get body "lr"))
                               snap   (ui-app/snapshot a)
                               spec   (get wasm-train-lenses "learning-rate")
                               pb     (lens/apply-lens-spec spec (:world snap) new-lr)]
                           (if (not (:ok pb))
                             {:status    422
                              :resp-body (ec.data.codec.json/encode {:ok false :status 422 :error "lr-out-of-bounds"})}
                             (let [txr (ui-app/transact! a (:tx pb))]
                               {:status    200
                                :resp-body (ec.data.codec.json/encode {:ok true :status 200 :tx (:tx txr) :lr new-lr})})))

                         (and (= m "GET") (ec.str/starts-with? p "/as-of/") a)
                         (let [raw (ec.str/subs p 7 (count p))
                               prs (ec.str/parse-int raw)
                               tx  (if (and prs (first prs)) (first prs) 0)
                               w   (:world (ui-app/as-of a tx))
                               ts  (get w :train/state)]
                           {:status    200
                            :resp-body (ec.data.codec.json/encode {:epoch (:epoch ts)
                                                        :lr    (:lr ts)
                                                        :scale (:scale ts)
                                                        :bias  (:bias ts)})})

                         :else nil)))})]
    (reset! app-ref app)
    (assoc app :pkg pkg :xs xs :ys ys)))

;; Canonical alias so all existing callers (`02-interactive-physics-sim`, tests)
;; automatically run on the unified Zero-JS WASM `ui.render` stack!
(def mount-train-board! mount-wasm-board!)

(defn step-wasm-board!
  "Run `steps` live single-VkCommandBuffer GPU epochs at the currently steered `:lr`
   and push the compact checkpoint datom over binary ETF WS to every browser WASM tab!"
  [board steps]
  (run-step-on-app! board (:pkg board) (:xs board) (:ys board) steps))

(defn step-epochs!
  "Trigger `steps` live single-VkCommandBuffer GPU training epochs via `POST /step`."
  [board steps]
  (let [resp (ec.http/request {:method "POST"
                               :url    (str (:url board) "/step")
                               :body   (ec.data.codec.json/encode {:steps steps})})
        body (ec.data.codec.json/decode (:body resp))]
    {:status    (:status resp)
     :tx        (get body "tx")
     :epoch     (get body "epoch")
     :scale     (get body "scale")
     :bias      (get body "bias")
     :lr        (get body "lr")
     :graph-us  (get body "graph-us")
     :dom-patch (get body "dom-patch")}))

(defn steer-lr!
  "Submit a browser learning-rate putback edit via `POST /putback` (422 if out of bounds)."
  [board new-lr]
  (let [resp (ec.http/request {:method "POST"
                               :url    (str (:url board) "/putback")
                               :body   (ec.data.codec.json/encode {:lr new-lr})})
        body (ec.data.codec.json/decode (:body resp))]
    {:status (:status resp) :ok (get body "ok") :tx (get body "tx") :lr (get body "lr")}))

(defn checkpoint-as-of
  "Time-travel to historical training checkpoint `tx-id` via `GET /as-of/:tx`."
  [board tx-id]
  (let [resp (ec.http/request {:method "GET" :url (str (:url board) "/as-of/" tx-id)})
        body (ec.data.codec.json/decode (:body resp))]
    {:status (:status resp)
     :epoch  (get body "epoch")
     :lr     (get body "lr")
     :scale  (get body "scale")
     :bias   (get body "bias")}))

(defn stop-wasm-board! [board]
  (ui-app/stop! board))

(def stop-train-board! stop-wasm-board!)
