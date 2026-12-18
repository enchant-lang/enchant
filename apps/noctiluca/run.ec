(ec.sys/add-load-path "packages/gaming/src")
(ec.sys/add-load-path "apps/noctiluca/src")
(ns noctiluca.run
  "Serve an isolated garden per browser tab. The server retains no player data."
  (:require [noctiluca :as game]
            [gaming.web :as gweb]
            [ec.data.json :as json]))

(defn- response [status mime data]
  {:status status :headers {"content-type" mime "cache-control" "no-store"} :resp-body data})

(defn- handler [conn]
  (let [path (:path conn)]
    (case path
      "/frame"
      (try
        (let [[seed track actions] (json/decode (:body conn))]
          (if (and (integer? seed) (<= 0 seed 99999)
                   (integer? track) (<= 0 track 4)
                   (vector? actions) (<= (count actions) 17)
                   (every? #(and (vector? %) (= 2 (count %)) (every? integer? %)) actions))
            (response 200 "application/json" (json/encode (game/frame seed track actions)))
            (response 400 "text/plain" "Invalid run")))
        (catch Exception _ (response 400 "text/plain" "Invalid frame")))
      "/" (response 200 "text/html; charset=utf-8" (ec.io.files/read "apps/noctiluca/index.html"))
      "/lagoon.png" (response 200 "image/png" (ec.io.files/read "apps/noctiluca/lagoon.png"))
      "/water.js" (response 200 "text/javascript" (ec.io.files/read "packages/gaming/src/hd2d/water.js"))
      "/sound.js" (response 200 "text/javascript" (ec.io.files/read "packages/gaming/src/sound.js"))
      "/api/v98/status" (let [r (gweb/v98-route :get "/api/v98/status" :noctiluca #(game/frame 0 0 []))]
                          {:status (:status r) :headers (:headers r) :resp-body (:body r)})
      "/api/v98/ux"     (let [r (gweb/v98-route :get "/api/v98/ux" :noctiluca nil)]
                          {:status (:status r) :headers (:headers r) :resp-body (:body r)})
      "/game.js" (response 200 "text/javascript" (ec.io.files/read "apps/noctiluca/game.js"))
      (response 404 "text/plain" "Missing asset"))))

(let [port (ec.edn/read-string (or (ec.sys/env "ENCHANT_PORT") "4097"))
      server (ec.http/serve! "127.0.0.1" port handler)]
  (println (str "Noctiluca • http://127.0.0.1:" (:port server)))
  (loop [] (receive [:stop] :ok (after 60000 (recur)))))
