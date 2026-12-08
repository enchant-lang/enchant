(ns ec.ui.train-board
  (:require [ec.actor    :as actor]
            [ec.gpu.diff :as gdiff]
            [ec.image    :as img]
            [ec.live-dom :as ldom]))

;; ============================================================================
;; ec.ui.train-board — Frontier 35: Live GPU Training Dashboard with Browser
;; Bidirectional `/putback` Learning-Rate Steering & `/as-of/:tx` Checkpoints!
;;
;; 100% pure Enchant (0 lines of Rust):
;;   - `GET /`         -> SSR HTML showing live model weights, epoch, MSE loss,
;;                        and editable `data-ec-lens="learning-rate"`
;;   - `POST /step`    -> Executes a live ~300 us Frontier 26 Vulkan epoch-graph
;;                        burst at the active learning rate, commits bitemporal
;;                        checkpoint to `ec.image`, returns minimal HTML row patch!
;;   - `POST /putback` -> Enforces formal learning-rate invariant (`0.001 <= lr <= 2.0`),
;;                        422 reject on invalid edits, 200 commit on valid edits!
;;   - `GET /as-of/:tx`-> Time-travels to any historical training checkpoint!
;; ============================================================================

(defn- render-checkpoint-row [epoch scale bias lr]
  (str "<tr data-ec-epoch=\"" epoch "\"><td>" epoch "</td><td>" scale "</td><td>" bias "</td><td>" lr "</td></tr>"))

(defn mount-train-board!
  "Mount a live interactive GPU training dashboard over `io_uring` HTTP."
  [opts]
  (let [title   (or (:title opts) "Enchant Live GPU Training Board")
        init-lr (double (or (:init-lr opts) 0.15))
        init-sc (double (or (:init-scale opts) 0.5))
        init-bi (double (or (:init-bias opts) 0.0))
        ast     (or (:ast opts) [:+ [:* [:+ [:* :x :x] [:* :x 2.0]] :scale] :bias])
        pkg     (gdiff/compile-differentiable-kernel ast 64)
        xs      (or (:xs opts) (mapv (fn [i] (/ (double i) 256.0)) (range 256)))
        ys      (or (:ys opts) (mapv (fn [x] (+ (* (+ (* x x) (* x 2.0)) 3.0) 1.5)) xs))
        db0     (:image (img/transact (img/new-image)
                                      [[:add :train/state :epoch 0]
                                       [:add :train/state :lr    init-lr]
                                       [:add :train/state :scale init-sc]
                                       [:add :train/state :bias  init-bi]]))
        t-actor
        (actor/start-server
          {:image db0 :epoch 0 :lr init-lr :scale init-sc :bias init-bi}
          {:call (fn [req st]
                   (let [op (first req)]
                     (cond
                       (= op :step)
                       (let [steps (or (second req) 10)
                             res   (gdiff/train-gpu-graph!
                                     pkg xs ys
                                     {:init-scale (:scale st)
                                      :init-bias  (:bias st)
                                      :lr         (:lr st)
                                      :steps      steps})
                             ep    (+ (:epoch st) steps)
                             sc    (:scale res)
                             bi    (:bias res)
                             txr   (img/transact (:image st)
                                                 [[:add :train/state :epoch ep]
                                                  [:add :train/state :scale sc]
                                                  [:add :train/state :bias  bi]
                                                  [:add :train/state :lr    (:lr st)]])
                             row   (render-checkpoint-row ep sc bi (:lr st))]
                         [{:tx (:tx-id txr) :epoch ep :scale sc :bias bi :lr (:lr st)
                           :graph-us (:graph-us res) :gpu? (:gpu? res) :dom-patch row}
                          (assoc st :image (:image txr) :epoch ep :scale sc :bias bi)])

                       (= op :putback-lr)
                       (let [new-lr (double (second req))
                             proj   (img/project-editable
                                      {:db/id :train/state :lr (:lr st)}
                                      :lr identity identity
                                      (fn [v] (and (>= v 0.001) (<= v 2.0))))
                             pb     (img/putback proj new-lr)]
                         (if (not (:ok pb))
                           [{:ok false :status 422 :error "lr-out-of-bounds"} st]
                           (let [txr (img/transact (:image st) (:tx pb))]
                             [{:ok true :status 200 :tx (:tx-id txr) :lr new-lr}
                              (assoc st :image (:image txr) :lr new-lr)])))

                       (= op :as-of)
                       (let [w  (img/as-of (:image st) (second req))
                             ts (get w :train/state)]
                         [{:epoch (:epoch ts) :lr (:lr ts) :scale (:scale ts) :bias (:bias ts)} st])

                       (= op :ssr)
                       (let [html (str "<!doctype html><html><head><title>" title "</title></head><body>"
                                       (ldom/render-editable-span :learning-rate (:lr st))
                                       "<table><tbody>"
                                       (render-checkpoint-row (:epoch st) (:scale st) (:bias st) (:lr st))
                                       "</tbody></table></body></html>")]
                         [html st])

                       :else [{:error :unknown} st])))})
        srv
        (ec.http/serve!
          "127.0.0.1" 0
          (fn [conn]
            (let [m (:method conn)
                  p (:path conn)]
              (cond
                (and (= m "GET") (= p "/"))
                {:status 200 :resp-body (actor/call t-actor [:ssr] 2000)}

                (and (= m "POST") (= p "/step"))
                (let [body  (ec.json/decode (:body conn))
                      steps (or (get body "steps") 10)
                      rep   (actor/call t-actor [:step steps] 5000)]
                  {:status 200 :resp-body (ec.json/encode rep)})

                (and (= m "POST") (= p "/putback"))
                (let [body (ec.json/decode (:body conn))
                      rep  (actor/call t-actor [:putback-lr (get body "value")] 2000)]
                  {:status (:status rep) :resp-body (ec.json/encode rep)})

                (and (= m "GET") (ec.str/starts-with? p "/as-of/"))
                (let [raw (ec.str/subs p 7 (count p))
                      prs (ec.str/parse-int raw)
                      tx  (if (and prs (first prs)) (first prs) 0)
                      rep (actor/call t-actor [:as-of tx] 2000)]
                  {:status 200 :resp-body (ec.json/encode rep)})

                :else {:status 404 :resp-body "not found"}))))]
    {:server  srv
     :actor   t-actor
     :reactor (:reactor srv)
     :url     (str "http://127.0.0.1:" (:port srv))}))

(defn step-epochs!
  "Trigger `steps` live GPU-graph epochs via `POST /step`."
  [board steps]
  (let [resp (ec.http/request {:method "POST"
                               :url    (str (:url board) "/step")
                               :body   (ec.json/encode {:steps steps})})
        body (ec.json/decode (:body resp))]
    {:status    (:status resp)
     :tx        (get body "tx")
     :epoch     (get body "epoch")
     :scale     (get body "scale")
     :bias      (get body "bias")
     :lr        (get body "lr")
     :graph-us  (get body "graph-us")
     :dom-patch (get body "dom-patch")}))

(defn steer-lr!
  "Submit a validated browser learning-rate edit via `POST /putback`."
  [board new-lr]
  (let [resp (ec.http/request {:method "POST"
                               :url    (str (:url board) "/putback")
                               :body   (ec.json/encode {:value (double new-lr)})})
        body (ec.json/decode (:body resp))]
    {:status (:status resp) :ok (get body "ok") :tx (get body "tx") :lr (get body "lr")}))

(defn checkpoint-as-of
  "Time-travel to historical training checkpoint `tx-id` via `GET /as-of/:tx`."
  [board tx-id]
  (let [resp (ec.http/request {:method "GET" :url (str (:url board) "/as-of/" tx-id)})
        body (ec.json/decode (:body resp))]
    {:status (:status resp)
     :epoch  (get body "epoch")
     :lr     (get body "lr")
     :scale  (get body "scale")
     :bias   (get body "bias")}))

(defn stop-train-board!
  [board]
  (ec.http/stop! (:id (:server board)))
  (actor/stop! (:actor board))
  :stopped)
