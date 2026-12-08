(ns ec.ui.app
  (:require [ec.actor  :as actor]
            [ec.dbsp   :as dbsp]
            [ec.image  :as img]
            [ec.lens   :as lens]))

;; ============================================================================
;; ec.ui.app — Canonical Unified Zero-JS Isomorphic Live Application Server
;;
;; 100% pure Enchant (0 lines of Rust, 0 `client.js`, 0 JSON on the WS wire!).
;; Unites:
;;   - Instant SSR first paint (`ec.html/render`) from the shared `:view`
;;   - Serves `enchant-browser.wasm` + pure-Enchant isomorphic client bundle +
;;     fixed ~50-line `wasm_abi.js` syscall trampoline
;;   - Binary ETF (`ec.bytes/term-encode`) WebSocket datom delta sync running on
;;     160-byte stackless M:N fibers (`ec.ws/upgrade` over shared `epoll` WsReactor)
;;   - Durable `ec.store`-backed bitemporal `ec.image` + fused `ec.dbsp`
;;   - Authoritative server-side `ec.lens` validation + `ec.pubsub` multi-tab fan-out
;; ============================================================================

(defn- read-asset-safe [path]
  (if (ec.fs/exists? path)
    (ec.fs/read path)
    nil))

(defn- read-text-safe [path]
  (if (ec.fs/exists? path)
    (ec.fs/read path)
    ""))

(defn- step-view-datoms [view datoms]
  (reduce (fn [v d]
            (let [op   (first d)
                  attr (nth d 2)
                  val  (if (> (count d) 3) (nth d 3) nil)]
              (if (= attr :row)
                (first (dbsp/step-pipeline v val (if (= op :add) 1 -1)))
                v)))
          view
          datoms))

(defn- build-browser-bundle [client-src]
  (str "(ns binary)\n(defn split [s sep & _] (ec.str/split s sep))\n"
       "(ns BeamLisp.Record)\n(defn record? [_] false)\n"
       "(ns BeamLisp.Ns.Rt)\n(defn key_del [m k] (if (map? m) (reduce (fn [acc pair] (if (= (first pair) k) acc (assoc acc (first pair) (second pair)))) {} (vec m)) m))\n"
       "(ns core)\n(defmacro declare [& names] nil)\n(defmacro defonce [nm expr] (list 'def nm expr))\n"
       "(defn double [x] (* 1.0 x))\n(defn repeat [n x] (mapv (fn [_] x) (range n)))\n"
       "(defn sorted-map? [_] false)\n(defn sorted-set? [_] false)\n(defn sorted? [_] false)\n"
       "(defn dissoc ([m] m) ([m k] (BeamLisp.Ns.Rt/key_del m k)) ([m k & ks] (reduce (fn [acc x] (BeamLisp.Ns.Rt/key_del acc x)) (BeamLisp.Ns.Rt/key_del m k) ks)))\n"
       "(defn name [x] (let [s (str x) s2 (if (and (> (count s) 0) (= (ec.str/subs s 0 1) \":\")) (ec.str/subs s 1 (count s)) s) parts (ec.str/split s2 \"/\")] (if (> (count parts) 1) (second parts) s2)))\n"
       "(ns user)\n\n"
       (read-text-safe "priv/std/ec/lens.ec") "\n\n"
       (read-text-safe "priv/std/ec/dbsp.ec") "\n\n"
       (read-text-safe "priv/std/ec/image.ec") "\n\n"
       (read-text-safe "priv/std/ec/ui/diff.ec") "\n\n"
       (read-text-safe "priv/std/ec/ui/dom.ec") "\n\n"
       (read-text-safe "priv/std/ec/ui/browser.ec") "\n\n"
       (or client-src "")))

(defn- render-ssr-document [title style-css body-html]
  (str "<!doctype html><html><head><meta charset=\"utf-8\">"
       "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
       "<title>" title "</title>"
       "<style id=\"ec-live-style\">" (or style-css "") "</style></head>"
       "<body><div id=\"ec-live-root\" "
       "data-ec-wasm=\"/__ec/enchant-browser.wasm\" "
       "data-ec-boot=\"/__ec/app.ec\" "
       "data-ec-ws=\"/__ec/ws\">"
       body-html
       "</div><script src=\"/__ec/wasm_abi.js\"></script></body></html>"))

(defn- validate-datoms-against-lenses [lenses world datoms]
  (reduce (fn [acc d]
            (if (not (:ok acc))
              acc
              (let [op (first d)
                    e  (nth d 1)
                    a  (nth d 2)
                    v  (if (> (count d) 3) (nth d 3) nil)
                    matched (reduce (fn [found pair]
                                      (let [sp (second pair)]
                                        (if (and (= (:entity sp) e) (= (:attr sp) a))
                                          sp
                                          found)))
                                    nil
                                    (vec lenses))]
                (if (and (= op :add) matched (:valid? matched) (not ((:valid? matched) v)))
                  {:ok false :why (str "invariant-violation:" (name a) "=" v)}
                  acc))))
          {:ok true}
          datoms))

(defn mount!
  "Mount a unified Zero-JS Isomorphic Live `ec.ui.app` server over `io_uring`
   HTTP + stackless `epoll` M:N WebSocket fibers.
   `spec`:
     :host        (default \"127.0.0.1\")
     :port        (default 0)
     :title       HTML document title
     :topic       pubsub topic string
     :store-dir   optional directory for persistent `ec.store`-backed `ec.image`
     :seed-datoms optional initial datoms (committed only if image is empty)
     :dbsp-plan   vector of `ec.dbsp` pipeline stages
     :lenses      map of lens-name -> `{:entity :attr :default :valid? ...}`
     :view        shared `(fn [ctx] hiccup)` for SSR and WASM
     :client-src  pure Enchant client bootstrap calling `(ec.ui.browser/boot! ...)`
     :style       optional CSS string"
  [spec]
  (let [host       (or (:host spec) "127.0.0.1")
        port       (or (:port spec) 0)
        title      (or (:title spec) "Enchant Isomorphic Live")
        topic      (or (:topic spec) (str "ec.ui.app:" (ec.time/monotonic :nanosecond)))
        plan       (or (:dbsp-plan spec) [])
        lenses     (or (:lenses spec) {})
        on-cmd     (:on-cmd spec)
        view-fn    (or (:view spec) (fn [_] [:div "Enchant Live"]))
        style-css  (or (:style spec) "")
        bundle     (build-browser-bundle (:client-src spec))
        wasm-bytes (or (read-asset-safe "priv/assets/enchant-browser.wasm") "")
        abi-js     (read-text-safe "priv/std/ec/ui/wasm_abi.js")
        img0       (if (:store-dir spec)
                     (img/open-store-image (:store-dir spec))
                     (img/new-image))
        img1       (if (and (= (img/latest-tx img0) 0) (not (empty? (:seed-datoms spec))))
                     (:image (img/transact img0 (:seed-datoms spec)))
                     img0)
        v1         (reduce (fn [v ent] (step-view-datoms v (:datoms ent)))
                           (dbsp/compile-view plan)
                           (:tx-log img1))
        app-ref    (atom nil)
        ;; Single authoritative stackless M:N actor owning bitemporal image + DBSP!
        hub-pid
        (actor/start-server
          {:image img1 :view v1 :lenses lenses :topic topic}
          {:call (fn [req st]
                   (let [op (first req)]
                     (cond
                       (= op :transact)
                       (let [datoms (second req)
                             chk    (validate-datoms-against-lenses (:lenses st)
                                                                    (img/current-world (:image st))
                                                                    datoms)]
                         (if (not (:ok chk))
                           [{:ok false :why (:why chk)} st]
                           (let [txr (img/transact (:image st) datoms)
                                 v2  (step-view-datoms (:view st) datoms)
                                 bin (ec.bytes/term-encode {:op :sync-delta
                                                            :tx (:tx-id txr)
                                                            :datoms datoms})]
                             (ec.pubsub/broadcast (:topic st) [:ec.ui/broadcast bin])
                             [{:ok true :tx (:tx-id txr) :totals (:group-totals v2)}
                              (assoc st :image (:image txr) :view v2)])))

                       (= op :client-sync)
                       (let [since  (or (nth req 1) 0)
                             datoms (or (nth req 2) [])
                             sender (nth req 3)
                             chk    (validate-datoms-against-lenses (:lenses st)
                                                                    (img/current-world (:image st))
                                                                    datoms)]
                         (if (not (:ok chk))
                           [{:ok false :why (:why chk)} st]
                           (let [missing (img/deltas-since (:image st) since)
                                 st2     (if (empty? datoms)
                                           st
                                           (let [txr (img/transact (:image st) datoms)
                                                 v2  (step-view-datoms (:view st) datoms)
                                                 bct (ec.bytes/term-encode {:op :sync-delta
                                                                            :tx (:tx-id txr)
                                                                            :datoms datoms})]
                                             ;; Fan out client's newly committed datoms to OTHER tabs!
                                             (ec.pubsub/broadcast (:topic st) [:ec.ui/broadcast-except sender bct])
                                             (when on-cmd
                                               (doseq [d datoms]
                                                 (when (and (= (first d) :add) (= (nth d 1) :cmd/req))
                                                   (let [cmd-val (nth d 3)]
                                                     (ec.proc/spawn-fiber
                                                       (fn []
                                                         (try
                                                           (when-let [a @app-ref] (on-cmd a cmd-val))
                                                           (catch e
                                                             (println "[ec.ui.app] on-cmd error:" e)))))))))
                                             (assoc st :image (:image txr) :view v2)))
                                 new-tx  (img/latest-tx (:image st2))
                                 reply   (ec.bytes/term-encode {:op     :sync-delta
                                                                :tx     new-tx
                                                                :ack?   true
                                                                :datoms missing})]
                             [{:ok true :tx new-tx :reply-bin reply} st2])))

                       (= op :init-sync)
                       (let [im  (:image st)
                             tx  (img/latest-tx im)
                             ds  (img/deltas-since im 0)
                             bin (ec.bytes/term-encode {:op :sync-delta :init? true :tx tx :datoms ds})]
                         [{:ok true :tx tx :reply-bin bin} st])

                       (= op :snapshot)
                       (let [im (:image st)
                             lt (img/latest-tx im)]
                         [{:tx        lt
                           :latest-tx lt
                           :world     (img/current-world im)
                           :totals    (:group-totals (:view st))
                           :counts    (:group-counts (:view st))
                           :locals    {}
                           :connected? true
                           :pending   0}
                          st])

                       (= op :as-of)
                       (let [tx (second req)]
                         [{:tx tx :world (img/as-of (:image st) tx)} st])

                       (= op :close-store)
                       (do
                         (img/close-image! (:image st))
                         [:closed st])

                       :else [{:error :unknown-op} st])))})
        srv
        (ec.http/serve!
          host
          port
          (fn [conn]
            (let [m (:method conn)
                  p (:path conn)]
              (cond
                (and (= m "HEAD") (= p "/"))
                {:status 200 :headers {"content-type" "text/html; charset=utf-8"} :resp-body ""}

                (and (= m "GET") (= p "/"))
                (let [snap (actor/call hub-pid [:snapshot] 2000)
                      html (ec.html/render (view-fn snap))]
                  {:status    200
                   :headers   {"content-type" "text/html; charset=utf-8"}
                   :resp-body (render-ssr-document title style-css html)})

                (and (= m "GET") (= p "/__ec/enchant-browser.wasm"))
                {:status    200
                 :headers   {"content-type" "application/wasm"}
                 :resp-body wasm-bytes}

                (and (= m "GET") (= p "/__ec/wasm_abi.js"))
                {:status    200
                 :headers   {"content-type" "application/javascript; charset=utf-8"}
                 :resp-body abi-js}

                (and (= m "GET") (= p "/__ec/app.ec"))
                {:status    200
                 :headers   {"content-type" "text/plain; charset=utf-8"}
                 :resp-body bundle}

                (= p "/__ec/ws")
                (ec.ws/upgrade
                  conn
                  {:init
                   (fn [_]
                     (let [me  (ec.proc/self)
                           _   (ec.pubsub/subscribe topic me)
                           res (actor/call hub-pid [:init-sync] 2000)]
                       (if (:ok res)
                         [:push :binary (:reply-bin res) {:pid me}]
                         {:pid me})))
                   :handle-in
                   (fn [[payload kind] ws-st]
                     (if (= kind :binary)
                       (let [msg (ec.bytes/term-decode payload)]
                         (if (= (:op msg) :client-sync)
                           (let [res (actor/call hub-pid
                                                 [:client-sync (:since-tx msg) (:datoms msg) (:pid ws-st)]
                                                 2000)]
                             (if (:ok res)
                               [:push :binary (:reply-bin res) ws-st]
                               [:push :binary
                                (ec.bytes/term-encode {:op :denied :why (:why res)})
                                ws-st]))
                           [:ok ws-st]))
                       [:ok ws-st]))
                   :handle-info
                   (fn [msg ws-st]
                     (if (vector? msg)
                       (let [tag (first msg)]
                         (cond
                           (= tag :ec.ui/broadcast)
                           [:push :binary (second msg) ws-st]

                           (and (= tag :ec.ui/broadcast-except)
                                (not= (second msg) (:pid ws-st)))
                           [:push :binary (nth msg 2) ws-st]

                           :else [:ok ws-st]))
                       [:ok ws-st]))
                   :terminate
                   (fn [_ ws-st]
                     (ec.pubsub/unsubscribe topic (:pid ws-st))
                     :ok)})

                :else
                {:status 404 :resp-body "not found"}))))]
    (let [app-map {:server  srv
                   :hub     hub-pid
                   :topic   topic
                   :port    (:port srv)
                   :reactor (:reactor srv)
                   :url     (str "http://" host ":" (:port srv))}]
      (reset! app-ref app-map)
      app-map)))

(defn transact!
  "Authoritatively commit `datoms` on the server and push O(|Delta|) binary ETF
   frames immediately to every connected browser WASM tab!"
  [app datoms]
  (actor/call (:hub app) [:transact datoms] 2000))

(defn snapshot
  "Read the current server snapshot (O(1) world + DBSP materialized totals)."
  [app]
  (actor/call (:hub app) [:snapshot] 2000))

(defn as-of
  "Time-travel query against the server's bitemporal `ec.image`."
  [app tx-id]
  (actor/call (:hub app) [:as-of tx-id] 2000))

(defn stop!
  "Gracefully shut down HTTP/WS server, checkpoint `ec.store`, and stop hub actor."
  [app]
  (ec.http/stop! (:id (:server app)))
  (actor/call (:hub app) [:close-store] 2000)
  (actor/stop! (:hub app))
  :stopped)
