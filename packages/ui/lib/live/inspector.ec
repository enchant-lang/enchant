;; Opt-in SDK development UI over bounded read-only observations.
;; Follows tooling.pulse/with-chip; uses the existing live:patch browser seam.
(ns live.inspector
  (:require [live.observatory :as observations] [ui.style.tokens :as token]
            [bl.json :as json] [runtime.activity :as activity] [web]))

(defn- asset [options file]
  (if-let [root (or (:assets-root options) (System/get_env "ENCHANT_INSPECTOR_ROOT"))]
    (File/read! (Path/join root file))
    (web/asset (str "lib/live/" file))))

(defn- chip [reader]
  (let [scale (json/encode (select-keys (token/theme) [:space :radius :color :text]))]
    [[:div {:id "enchant-inspector-source" :key "enchant-inspector"
            :data-tool-run (str (activity/current-id))
            :data-check-error (str (activity/quick-error reader))
            :data-loom-scale (if (<= (count scale) 16384) scale "{}") }]
     [:script {:src "/__enchant/inspector.js" :defer true :key "enchant-inspector-script"}]]))

(defn decorate
  "Inject the small dock only for an authorized development viewer. The shadow
   DOM is portalled outside the app's patch root; the marker carries its theme."
  ([screen authorize] (decorate screen authorize nil))
  ([screen authorize reader]
   (fn [context]
    (if (= true (authorize (:me context)))
      (activity/with-reader reader
        (fn [] (activity/with-operation :render {:subject "Page"}
          (fn [] [:div {:data-enchant-app ""} (screen context) (chip reader)]))))
      (screen context)))))

(defn- instrument-intent [entry authorize reader]
  (let [perform (if (map? entry) (:perform entry) entry)]
    (if-not (fn? perform) entry
      (let [wrapped (fn [conn payload me]
                      (if (= true (authorize me))
                        (activity/with-reader reader #(perform conn payload me))
                        (perform conn payload me)))]
        (if (map? entry) (assoc entry :perform wrapped) wrapped)))))

(defn close! [app]
  (when-let [pid (:live/save-watcher app)]
    (when (Process/alive? pid) (GenServer/stop pid)))
  (when-let [reader (:live/inspector app)] (activity/close! reader))
  nil)

(defn- prod-env? []
  (let [e (or (ec.core.functions/apply :Elixir.System :get_env (list "EC_ENV"))
              (ec.core.functions/apply :Elixir.System :get_env (list "BL_ENV"))
              "")]
    (or (= "production" e) (= "prod" e))))

(defn serve-options
  "Resolve the launch preference for a synchronously started Live listener.
   Opt-out in development: enabled by default unless running in a release image,
   EC_ENV/BL_ENV=production|prod, EC_DEVTOOLS=0, :bl.serve/devtools :off, or
   explicit `:enabled? false`."
  [options]
  (let [off? (or (= "release" (ec.core.functions/apply :Elixir.System :get_env (list "BEAM_LISP_IMAGE")))
                 (prod-env?)
                 (= "0" (ec.core.functions/apply :Elixir.System :get_env (list "EC_DEVTOOLS")))
                 (= :off (Process/get :bl.serve/devtools))
                 (= false options)
                 (and (map? options) (= false (:enabled? options))))]
    (if off?
      {}
      (let [opts (if (map? options) options {})]
        (cond-> (assoc opts :enabled? true)
          (not (fn? (:authorize opts))) (assoc :authorize (fn [_] true)))))))

(defn attach
  "Opt-in app decoration. Retains the SDK snapshot/auth boundary and composes
   existing HTTP routes. Optional :assets-root supplies app-owned UI assets."
  [app options]
  (if-not (= true (:enabled? options)) app
    (let [authorize (:authorize options)
          _ (when-not (fn? authorize) (throw "Inspector needs host authorization"))
          assets (into {} (map (fn [[path file]]
                    (let [bytes (asset options file)]
                      (when (> (count bytes) 65536) (throw "Inspector asset exceeds 64 KiB"))
                      [path bytes]))
                   [["/__enchant/inspector.js" "inspector.js"]
                    ["/__enchant/inspector.css" "inspector.css"]]))
          reader (activity/open)
          model (try (observations/open (assoc options :activity reader))
                  (catch e (activity/close! reader) (throw e)))
          read-snapshot (observations/handler model authorize)
          previous (:http app)
          watcher (when-let [entry (Process/get :bl.serve/entry)]
                    (BeamLisp.Loader/ensure_loaded "bl.dev-source")
                    (let [[status value] ((BeamLisp.Env/fetch! "bl.dev-source" "watch!")
                                           (BeamLisp/cwd) (Path/dirname entry) reader)]
                      (if (= :ok status) value
                        (do (IO/puts :stderr (str "bl serve: save checks unavailable: " (pr-str value))) nil))))]
      (assoc app
        :live/inspector reader
        :live/save-watcher watcher
        :intents (into {} (map (fn [[op entry]] [op (instrument-intent entry authorize reader)]) (:intents app {})))
        :routes (mapv (fn [[path screen]] [path (decorate screen authorize reader)]) (:routes app))
        :http (fn [conn path]
          (if (or (= path "/__enchant") (contains? assets path))
            (let [conn (web/resp-header conn "cache-control" "no-store")]
              (cond
                (not= true (authorize (web/private conn :me))) (web/text conn 404 "not found")
                (not= "get" (web/method conn)) (web/text conn 405 "GET required")
                (= path "/__enchant") (web/text (web/resp-header conn "location" "/") 302 "")
                (= path "/__enchant/inspector.js") (web/js conn (get assets path))
                :else (web/bytes conn "text/css" (get assets path))))
            (or (read-snapshot conn path) (when previous (previous conn path)))))))))
