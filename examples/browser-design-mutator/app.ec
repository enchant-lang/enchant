(ns examples.browser-design-mutator.app
  (:require [examples.browser-design-mutator.build_static :as bs]))

;; ============================================================================
;; Browser Design Mutator — Static File Dev Server
;;
;; There is NO server application logic and NO WebSocket backend!
;; Requiring `build-static` compiles the entire app into `dist/`:
;;   index.html, loom_base.css, enchant-browser.wasm, wasm_abi.js,
;;   app.ec, llm_worker.js, webgpu_region.js
;;
;; This script simply serves that static `dist/` folder over HTTP.
;; You can equally deploy `dist/` to GitHub Pages, S3, Cloudflare Pages,
;; or run `python3 -m http.server -d examples/browser-design-mutator/dist 8766`.
;; ============================================================================

(def ^:private STATIC-ROUTES
  {"/"                     ["living-loom.html"     "text/html; charset=utf-8"               "no-cache"]
   "/living-loom.html"     ["living-loom.html"     "text/html; charset=utf-8"               "no-cache"]
   "/index.html"           ["index.html"           "text/html; charset=utf-8"               "no-cache"]
   "/loom_base.css"        ["loom_base.css"        "text/css; charset=utf-8"                "public, max-age=3600"]
   "/enchant-browser.wasm" ["enchant-browser.wasm" "application/wasm"                       "public, max-age=3600"]
   "/wasm_abi.js"          ["wasm_abi.js"          "application/javascript; charset=utf-8"  "no-cache"]
   "/app.ec"               ["app.ec"               "text/plain; charset=utf-8"              "no-cache"]
   "/llm_worker.js"        ["llm_worker.js"        "application/javascript; charset=utf-8"  "no-cache"]
   "/webgpu_region.js"     ["webgpu_region.js"     "application/javascript; charset=utf-8"  "no-cache"]})

(defn start-static-server! []
  (let [dist-dir (or (ec.sys/env "BDM_DIST_DIR") "examples/browser-design-mutator/dist")
        port-env (ec.sys/env "PORT")
        parsed-p (when port-env (ec.str/parse-int port-env))
        port     (cond (number? parsed-p) (int parsed-p)
                       (and parsed-p (first parsed-p)) (int (first parsed-p))
                       :else 8765)
        host     (or (ec.sys/env "HOST") "127.0.0.1")
        cache    (reduce
                   (fn [acc pair]
                     (let [route (first pair)
                           spec  (second pair)
                           fname (nth spec 0)
                           ctype (nth spec 1)
                           cc    (nth spec 2)]
                       (assoc acc route
                              {:status    200
                               :headers   {"content-type"  ctype
                                           "cache-control" cc}
                               :resp-body (ec.io.files/read (str dist-dir "/" fname))})))
                   {}
                   (vec STATIC-ROUTES))
        handler  (fn [conn]
                   (let [m    (or (:method conn) "GET")
                         raw  (or (:path conn) "/")
                         qpos (let [parts (ec.str/split raw "?")] (first parts))
                         hit  (get cache qpos)]
                     (cond
                       (and (= m "HEAD") hit)
                       (assoc hit :resp-body "")

                       (and (= m "GET") hit)
                       hit

                       :else
                       {:status 404
                        :headers {"content-type" "text/plain; charset=utf-8"}
                        :resp-body "Not Found"})))
        _srv     (ec.http/serve! host port handler)]
    (println (str "[enchant-living-loom] Serving 100% STATIC WASM bundle on http://" host ":" port
                  " (dir=" dist-dir " | zero backend | zero WebSocket)"))
    (loop []
      (ec.system.process/sleep 1000)
      (recur))))

(start-static-server!)
