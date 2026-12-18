(ns gaming.web
  "Eidolon v0.3 HTTP + WebGL2 Game Server (`ec.http/serve!`).

   Serves the full 10-sanctuary stylized 3D WebGL2 game AND authoritative Enchant APIs:
     GET  /                    -> Full 3D WebGL2 + Menu + Sanctuary Map + Cloak Wardrobe + Thrill Lab
     GET  /api/campaign        -> Compiled 3D Diorama Scene IR + Verified Thrill & Octalysis telemetry
     GET  /api/thrill          -> Campaign Thrill Pacing Curve & Octalysis breakdown
     GET  /api/health          -> Engine health & campaign metadata
     POST /api/verify-replay   -> Bit-exact headless replay in `gaming.engine` + SHA-256 + Stars
     POST /api/compile-custom  -> Live Level Forge: validate, compile 3D diorama & score Thrill!"
  (:require [gaming.dsl :as dsl]
            [gaming.scene :as scene]
            [gaming.argus :as argus]
            [gaming.thrill :as thr]
            [gaming.levels.sunspire :as sun]
            [gaming.render.webgl2 :as webgl2]
            [gaming.gpu :as gpu]
            [gaming.ledger :as ledger]
            [gaming.ux :as gux]
            [ec.data.json :as json]))

(defn json-resp [status data]
  {:status status
   :headers {"content-type" "application/json; charset=utf-8"
             "cache-control" "no-store"}
   :body (json/encode data)})

(defn- html-resp [body]
  {:status 200
   :headers {"content-type" "text/html; charset=utf-8"
             "cache-control" "no-store"}
   :body body})

(defn- parse-tape [tape]
  (mapv (fn [frame]
          (set (map keyword frame)))
        (or tape [])))

(defn norm-method [m]
  (cond
    (keyword? m) m
    (string? m)  (keyword (clojure.string/lower-case m))
    :else        :get))

(defn- enrich-with-thrill [levels]
  (mapv (fn [lvl]
          (let [plan (get sun/canonical-plans (:id lvl))
                sol  (when plan (thr/choreograph lvl plan))
                tr   (thr/rate-level lvl sol)]
            (assoc (scene/compile-diorama lvl) :thrill tr)))
        levels))

(defn v98-route
  "Shared Enchant v0.98 inspection & UX JSON routes for all gaming HTTP servers."
  [meth path game-id world-fn]
  (cond
    (and (= meth :get) (= path "/api/v98/status"))
    (let [sh (gpu/compile-shader-suite)
          certs (ledger/certify-gaming-tx-fns!)]
      (json-resp 200 {:game (name game-id)
                      :shader-count (:count sh)
                      :spirv-words (get-in sh [:spirv-compositor :word-count])
                      :deftx-verified (count (filter #(= :verified (:status %)) certs))
                      :inspect (when world-fn (ledger/inspect-world game-id (world-fn)))}))

    (and (= meth :get) (= path "/api/v98/ux"))
    (let [sc (gux/evaluate-game-page game-id)]
      (json-resp 200 {:game (name game-id)
                      :overall (:overall sc)
                      :grade (:grade sc)
                      :pass? (:pass? sc)
                      :wcag (:wcag sc)}))

    :else nil))

(defn make-handler
  "Build an HTTP handler compatible with both `ec.http/serve!` and Ring for a
   vector of compiled `gaming.dsl` levels."
  [levels]
  (let [by-id (atom (into {} (map (fn [l] [(name (:id l)) l]) levels)))
        dioramas (enrich-with-thrill levels)
        thrill-summary {:avg-thrill (/ (reduce + 0.0 (map #(get-in % [:thrill :score]) dioramas))
                                       (max 1 (count dioramas)))
                        :pacing-curve (mapv #(get-in % [:thrill :score]) dioramas)
                        :levels (mapv :thrill dioramas)}
        html-page (webgl2/render-html dioramas)]
    (fn [req]
      (let [raw-uri (or (:path req) (:uri req) "/")
            path (first (clojure.string/split raw-uri #"\?"))
            meth (norm-method (or (:method req) (:request-method req)))]
        (cond
          (and (or (= meth :get) (= meth :head))
               (or (= path "/") (= path "/index.html")))
          (if (= meth :head)
            {:status 200 :headers {"content-type" "text/html; charset=utf-8"} :body ""}
            (html-resp html-page))

          (and (= meth :get) (= path "/api/health"))
          (json-resp 200 {:engine "gaming" :version "0.3"
                          :levels (mapv #(name (:id %)) levels)
                          :renderer "webgl2-pbr-pcf2048-bloom"})

          (and (= meth :get) (= path "/api/campaign"))
          (json-resp 200 {:levels dioramas})

          (and (= meth :get) (= path "/api/thrill"))
          (json-resp 200 thrill-summary)

          (or (= path "/api/v98/status") (= path "/api/v98/ux"))
          (or (v98-route meth path :sunspire #(eng/create-session (first levels)))
              (json-resp 404 {:error "Not found" :path path}))

          (and (= meth :post) (= path "/api/verify-replay"))
          (try
            (let [payload (json/decode (or (:body req) "{}"))
                  lid (or (get payload "level_id") (get payload :level_id))
                  lvl (get @by-id lid)]
              (if-not lvl
                (json-resp 404 {:error (str "Unknown level_id: " lid)})
                (let [echo-tapes (mapv parse-tape (or (get payload "echo_tapes") (get payload :echo_tapes) []))
                      player-tape (parse-tape (or (get payload "player_tape") (get payload :player_tape) []))
                      cert (argus/certify-replay! lvl {:echo-tapes echo-tapes :player-tape player-tape})]
                  (json-resp 200 cert))))
            (catch Exception e
              (json-resp 400 {:error (str e)})))

          (and (= meth :post) (= path "/api/compile-custom"))
          (try
            (let [payload (json/decode (or (:body req) "{}"))
                  raw-tiles (or (get payload "tiles") (get payload :tiles) [])
                  mood-k (keyword (or (get payload "mood") (get payload :mood) "sunspire-dawn"))
                  title  (or (get payload "name") (get payload :name) "Custom Sanctuary")
                  max-e  (int (or (get payload "max_echoes") (get payload :max_echoes) 2))
                  lvl    (dsl/parse-level {:id :custom-forge :name title :subtitle "Forged Live in Enchant"
                                           :chapter "Level Forge" :mood mood-k :max-echoes max-e
                                           :hint "Custom sanctuary forged live via Eidolon DSL!"
                                           :tiles (vec raw-tiles)})
                  v      (dsl/validate-level lvl)]
              (if-not (:ok? v)
                (json-resp 400 {:ok? false :findings (mapv #(-> % (update :code name) (update :severity name)) (:findings v))})
                (let [tr (thr/rate-level lvl nil)
                      diorama (assoc (scene/compile-diorama lvl) :thrill tr)]
                  (swap! by-id assoc "custom-forge" lvl)
                  (json-resp 200 {:ok? true :diorama diorama :thrill tr}))))
            (catch Exception e
              (json-resp 400 {:ok? false :error (str e)})))

          :else
          (json-resp 404 {:error "Not found" :path path}))))))

(defn serve!
  "Serve an Eidolon campaign over HTTP with live WebGL2 3D rendering, Thrill
   telemetry, Level Forge, and authoritative Enchant replay verification."
  ([levels] (serve! levels {}))
  ([levels {:keys [host port block?] :or {host "127.0.0.1" port 4088 block? false}}]
   (let [handler (make-handler levels)
         srv (ec.http/serve! host port handler)]
     (println (str "✦ Gaming Engine v0.3 — Echoes of Sunspire"))
     (println (str "  Serving " (count levels) " sanctuaries at http://" host ":" (:port srv) "/"))
     (if block?
       (loop [] (receive [:stop] :ok (after 60000 (recur))))
       srv))))
