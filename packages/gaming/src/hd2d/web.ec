(ns gaming.hd2d.web
  "SUNFORGE VALLEY — Pure-Enchant Single-Source HTTP + WebSocket Server.

   Architecture:
     - Single authoritative `gaming.hd2d.engine` multiverse world stepped at 20 Hz
       by a lightweight Enchant actor (`ec.system.process/spawn` + `receive/after 50`).
     - Zero duplicate JS simulation: frames stream to all connected browsers over
       native stackless WebSockets (`ec.ws/upgrade` + `ec.pubsub/broadcast`).
     - Binary-safe cached static serving of all 20 hand-painted gouache sprites
       & 2D tangent-space normal maps (`/assets/hd2d/*.png`).
     - Endpoints:
         GET  /                  -> Thin HD-2D Normal-Mapped WebGL2 Viewport
         GET  /ws                -> Live 20 Hz WebSocket stream + user intent channel
         GET  /assets/hd2d/*.png -> Hand-painted sprites & tangent-space normal maps
         GET  /api/health        -> Engine & world health metadata
         GET  /api/state         -> Initial valley + live frame snapshot
         POST /api/intent        -> Thin user intent fallback (place/drag-belt/remove/undo/preset/sun)
         GET  /api/forecast      -> Zero-copy 240-tick `datom.db.multiverse` Forecast
         GET  /api/swarm         -> Live 4-Persona Empirical AI Playtester Swarm"
  (:require [clojure.string :as str]
            [ec.data.json :as json]
            [gaming.dbsp :as dbsp]
            [gaming.hd2d.engine :as eng]
            [gaming.hd2d.swarm :as swarm]
            [gaming.hd2d.viewport :as vp]
            [gaming.web :as gweb]))

(def ^:private asset-files
  ["spire.png" "spire_n.png"
   "extractor.png" "extractor_n.png"
   "crucible.png" "crucible_n.png"
   "pylon.png" "pylon_n.png"
   "catapult.png" "catapult_n.png"
   "catcher.png" "catcher_n.png"
   "tree.png" "tree_n.png"
   "vein_sun.png" "vein_sun_n.png"
   "vein_moon.png" "vein_moon_n.png"
   "grass.png" "grass_n.png"])

(defn- load-asset-cache []
  (into {}
        (keep (fn [fname]
                (let [p (str "packages/gaming/assets/hd2d/" fname)]
                  (try
                    (let [b (ec.io.files/read p)]
                      (when b [fname b]))
                    (catch _ nil))))
              asset-files)))

(defn valley-dto [v]
  {:width (:width v)
   :height (:height v)
   :spire (:spire v)
   :river (:river v)
   :veins (mapv (fn [[[x z] k]] {:x x :z z :kind (name k)}) (:veins v))
   :trees (:trees v)})

(defn- boot-world [mode]
  (let [m (case (str mode)
            "starter" :starter
            "empty"   :empty
            :showcase)
        w (eng/create-world (eng/default-valley) m)]
    ;; Warm up showcase factory until a Sky-Catapult artifact is visibly arcing mid-flight over the river!
    (when (= m :showcase)
      (dotimes [_ 52] (eng/step! w))
      (loop [extra 0]
        (when (and (< extra 40)
                   (not (some #(and (>= (:t %) 0.35) (<= (:t %) 0.65)) (:airborne @(:state w)))))
          (eng/step! w)
          (recur (inc extra)))))
    w))

(defn- handle-intent! [world-atom msg]
  (let [op (str (or (get msg "op") (get msg :op) ""))
        w  @world-atom]
    (case op
      "place"
      (let [kind (keyword (str (or (get msg "kind") (get msg :kind) "belt")))
            x    (int (or (get msg "x") (get msg :x) 0))
            z    (int (or (get msg "z") (get msg :z) 0))
            dir  (keyword (str (or (get msg "dir") (get msg :dir) "e")))]
        (eng/place! w {:kind kind :x x :z z :dir dir}))

      "drag-belt"
      (let [raw-path (or (get msg "path") (get msg :path) [])
            pts      (mapv (fn [pt] [(int (first pt)) (int (second pt))]) raw-path)]
        (eng/drag-belt! w pts))

      "remove"
      (let [x (int (or (get msg "x") (get msg :x) 0))
            z (int (or (get msg "z") (get msg :z) 0))]
        (eng/remove! w x z))

      "undo"
      (eng/undo! w)

      "set-sun"
      (let [ph (double (or (get msg "phase") (get msg :phase) 0.26))]
        (swap! (:state w) assoc :sun-phase (ec.math/clamp ph 0.0 1.0))
        {:ok? true})

      "load-preset"
      (let [mode (or (get msg "mode") (get msg :mode) "showcase")]
        (reset! world-atom (boot-world mode))
        {:ok? true :preset (str mode)})

      {:ok? false :error (str "Unknown intent: " op)})))

(defn- json-resp [status data]
  {:status status
   :headers {"content-type" "application/json; charset=utf-8"
             "cache-control" "no-store"}
   :resp-body (json/encode data)})

(defn- norm-method [m]
  (cond (keyword? m) m (string? m) (keyword (str/lower-case m)) :else :get))

(defn- query-param [raw-uri k]
  (let [parts (str/split (str raw-uri) #"\?" 2)]
    (when (> (count parts) 1)
      (some (fn [pair]
              (let [[pk pv] (str/split pair #"=" 2)]
                (when (= pk k) pv)))
            (str/split (second parts) #"&")))))

(defonce ^:private topic-seq (atom 0))

(defn make-server-ctx
  "Create the live single-source Sunforge Valley state, asset cache, and HTTP/WS handler."
  ([] (make-server-ctx {}))
  ([{:keys [preset] :or {preset :showcase}}]
   (let [world-atom (atom (boot-world preset))
         assets     (load-asset-cache)
         html-page  (vp/render-html)
         swarm-cache (atom nil)
         topic      (str "gaming.hd2d/" (swap! topic-seq inc))
         running?   (atom true)
         handler
         (fn [conn]
           (let [raw-uri (or (:path conn) (:uri conn) "/")
                 q-str   (or (:query conn) "")
                 full-q  (if (str/blank? q-str) raw-uri (str raw-uri "?" q-str))
                 path    (first (str/split raw-uri #"\?"))
                 meth    (norm-method (or (:method conn) (:request-method conn)))]
             (cond
               (and (or (= meth :get) (= meth :head))
                    (or (= path "/") (= path "/index.html")))
               (if (= meth :head)
                 {:status 200 :headers {"content-type" "text/html; charset=utf-8"} :resp-body ""}
                 {:status 200
                  :headers {"content-type" "text/html; charset=utf-8"
                            "cache-control" "no-store"}
                  :resp-body html-page})

               (and (= meth :get) (str/starts-with? path "/assets/hd2d/"))
               (let [fname (subs path (count "/assets/hd2d/"))
                     data  (get assets fname)]
                 (if data
                   {:status 200
                    :headers {"content-type" "image/png"
                              "cache-control" "public, max-age=3600"}
                    :resp-body data}
                   (json-resp 404 {:error "Asset not found" :asset fname})))

               (= path "/ws")
               (ec.ws/upgrade
                 conn
                 {:init
                  (fn [_]
                    (let [pid (ec.system.process/self)]
                      (ec.pubsub/subscribe topic pid)
                      {:pid pid :topic topic :booted? false}))
                  :handle-in
                  (fn [[payload kind] ws-st]
                    (when (= kind :text)
                      (when-let [msg (try (json/decode payload) (catch _ nil))]
                        (handle-intent! world-atom msg)))
                    (let [w @world-atom
                          pkt (json/encode {:valley (valley-dto (:valley w))
                                            :frame  (eng/frame-dto w)})]
                      [:push :text pkt (assoc ws-st :booted? true)]))
                  :handle-info
                  (fn [msg ws-st]
                    (if (and (vector? msg) (= (first msg) :hd2d/frame))
                      (if (:booted? ws-st)
                        [:push :text (second msg) ws-st]
                        (let [w @world-atom
                              pkt (json/encode {:valley (valley-dto (:valley w))
                                                :frame  (eng/frame-dto w)})]
                          [:push :text pkt (assoc ws-st :booted? true)]))
                      [:ok ws-st]))
                  :terminate
                  (fn [_ ws-st]
                    (ec.pubsub/unsubscribe (:topic ws-st) (:pid ws-st))
                    :ok)})

               (and (= meth :get) (= path "/api/health"))
               (let [w @world-atom
                     st @(:state w)]
                 (json-resp 200 {:engine "gaming"
                                 :game "sunforge-valley"
                                 :renderer "hd2d-webgl2-normal-mapped"
                                 :single-source "pure-enchant-datom-multiverse"
                                 :assets-loaded (count assets)
                                 :tick (:tick st)
                                 :essence (:essence st)}))

               (and (= meth :get) (= path "/api/state"))
               (do
                 (when-let [pm (query-param full-q "preset")]
                   (when (contains? #{"showcase" "starter" "empty"} pm)
                     (reset! world-atom (boot-world pm))))
                 (let [w @world-atom]
                   (json-resp 200 {:valley (valley-dto (:valley w))
                                   :frame  (eng/frame-dto w)})))

               (and (= meth :post) (= path "/api/intent"))
               (try
                 (let [msg (json/decode (or (:body conn) "{}"))
                       res (handle-intent! world-atom msg)
                       w   @world-atom]
                   (json-resp 200 {:result res :frame (eng/frame-dto w)}))
                 (catch Exception e
                   (json-resp 400 {:error (str e)})))

               (and (= meth :get) (= path "/api/forecast"))
               (json-resp 200 (eng/forecast! @world-atom 240))

               (and (= meth :get) (= path "/api/swarm"))
               (let [fresh? (= "1" (query-param full-q "fresh"))
                     res    (if (or fresh? (nil? @swarm-cache))
                              (let [r (swarm/run-playtester-swarm!)]
                                (reset! swarm-cache r)
                                r)
                              @swarm-cache)]
                 (json-resp 200 res))

               (and (= meth :get) (= path "/api/v98/logistics"))
               (let [d (dbsp/logistics-dbsp-init @world-atom)]
                 (json-resp 200 (dbsp/logistics-dbsp-report d)))

               (or (= path "/api/v98/status") (= path "/api/v98/ux"))
               (if-let [r (gweb/v98-route meth path :sunforge #(deref world-atom))]
                 {:status (:status r) :headers (:headers r) :resp-body (:body r)}
                 (json-resp 404 {:error "Not found" :path path}))

               :else
               (json-resp 404 {:error "Not found" :path path}))))]
     {:world world-atom :assets assets :topic topic :running? running? :handler handler})))

(defn serve!
  "Launch SUNFORGE VALLEY — Pure-Enchant HD-2D Normal-Mapped Factory Game Server."
  ([] (serve! {}))
  ([{:keys [host port preset block?] :or {host "127.0.0.1" port 4088 preset :showcase block? false}}]
   (let [ctx (make-server-ctx {:preset preset})
         srv (ec.http/serve! host port (:handler ctx))
         ticker
         (ec.system.process/spawn
           (fn []
             (loop []
               (receive
                 [:stop] :ok
                 (after 50
                   (when @(:running? ctx)
                     (let [w @(:world ctx)]
                       (eng/step! w)
                       (ec.pubsub/broadcast
                         (:topic ctx)
                         [:hd2d/frame (json/encode (eng/frame-dto w))])))
                   (recur))))))]
     (println "✦ Gaming Engine HD-2D — SUNFORGE VALLEY (Pure-Enchant Single-Source + WebGL2 Normal-Mapped Lighting)")
     (println (str "  Serving at http://" host ":" (:port srv) "/  (" (count (:assets ctx)) " painted PNGs & normal maps cached)"))
     (if block?
       (loop [] (receive [:stop] (do (reset! (:running? ctx) false) :ok) (after 60000 (recur))))
       (assoc srv :ticker ticker :ctx ctx)))))
