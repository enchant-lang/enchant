(ns gaming.leyforge.web
  "LEYFORGE: THE ARCANE AUTOMATON — Native `ec.http/serve!` Server (`gaming` engine).

   Endpoints:
     GET  /             -> Cel-Shaded 3D WebGL2 Fantasy Factorio + Live 4-Hour Z3 Proof Lab
     GET  /api/health   -> Engine & game metadata
     GET  /api/proof    -> Signed 3-Tier Efficient 4-Hour Thrill Proof Certificate (Z3 + MTL + Multiverse)
     POST /api/forecast -> Zero-copy `datom.db.multiverse` 240-tick Forecast & Bottleneck Heatmap!"
  (:require [gaming.web :as gweb]
            [gaming.leyforge.world :as lw]
            [gaming.leyforge.sim :as lsim]
            [gaming.leyforge.render-webgl2 :as rgl]
            [gaming.thrill.ecosystem :as eco]
            [ec.data.json :as json]))

(def ^:private json-resp gweb/json-resp)
(def ^:private norm-method gweb/norm-method)

(defn make-handler
  "Build HTTP handler for Leyforge with cached 3-tier Z3 4-hour proof certificate."
  []
  (let [world-map (lw/default-world-map)
        proof     (eco/prove-4h-thrill!)
        html-page (rgl/render-html world-map proof)]
    (fn [req]
      (let [raw-uri (or (:path req) (:uri req) "/")
            path    (first (clojure.string/split raw-uri #"\?"))
            meth    (norm-method (or (:method req) (:request-method req)))]
        (cond
          (and (or (= meth :get) (= meth :head))
               (or (= path "/") (= path "/index.html")))
          (if (= meth :head)
            {:status 200 :headers {"content-type" "text/html; charset=utf-8"} :body ""}
            {:status 200 :headers {"content-type" "text/html; charset=utf-8" "cache-control" "no-store"} :body html-page})

          (and (= meth :get) (= path "/api/health"))
          (json-resp 200 {:engine "gaming" :game "leyforge" :version "0.4"
                          :style "cel-shaded-fantasy-factorio"
                          :proven-hours (:duration-hours proof)
                          :proof-sha256 (:certificate-sha256 proof)})

          (and (= meth :get) (= path "/api/proof"))
          (json-resp 200 proof)

          (or (= path "/api/v98/status") (= path "/api/v98/ux"))
          (or (gweb/v98-route meth path :leyforge #(lsim/create-factory world-map))
              (json-resp 404 {:error "Not found" :path path}))

          (and (= meth :post) (= path "/api/forecast"))
          (try
            (let [payload (json/decode (or (:body req) "{}"))
                  m-list  (or (get payload "machines") (get payload :machines) [])
                  f       (lsim/create-factory world-map :empty)]
              (doseq [m m-list]
                (let [k (keyword (or (get m "kind") (get m :kind) "belt"))
                      x (int (or (get m "x") (get m :x) 0))
                      z (int (or (get m "z") (get m :z) 0))
                      d (keyword (or (get m "dir") (get m :dir) "e"))
                      rec (when-let [r (or (get m "recipe") (get m :recipe))] (keyword r))]
                  (when (not= k :spire)
                    (lsim/place-machine! f {:kind k :x x :z z :dir d :recipe rec}))))
              (json-resp 200 (lsim/forecast! f 240)))
            (catch Exception e
              (json-resp 400 {:error (str e)})))

          :else
          (json-resp 404 {:error "Not found" :path path}))))))

(defn serve!
  "Serve LEYFORGE: The Arcane Automaton over HTTP."
  ([] (serve! {}))
  ([{:keys [host port block?] :or {host "127.0.0.1" port 4088 block? false}}]
   (let [h   (make-handler)
         srv (ec.http/serve! host port h)]
     (println "✦ Gaming Engine v0.4 — LEYFORGE: The Arcane Automaton (Cel-Shaded Fantasy Factorio)")
     (println (str "  Serving at http://" host ":" (:port srv) "/"))
     (if block?
       (loop [] (receive [:stop] :ok (after 60000 (recur))))
       srv))))
