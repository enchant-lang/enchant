(ns studio.node (:require [studio.atlas :as atlas] [studio.desk :as desk] [studio.document :as studio] [ec.ui.app :as app]
                         [ec.code.notebook :as book] [ec.ui.org :as org]))
(def path (or (ec.sys/env "FOLIO_FILE") "examples/studio/garden.ec.org"))
(def source (ec.fs/read path))
(def data (atlas/catalog source (studio/project source) path))
(defn screen [ctx] (studio.desk/view ctx))
(defn handle [kind term val st] (studio.desk/handle kind term val st))
(defn asset [path mime] {:status 200 :headers {"content-type" mime} :resp-body (ec.fs/read path)})
(defn assets [_ p]
  (cond
    (= p "/favicon.ico") {:status 204 :resp-body ""}
    (= p "/garden.svg") (asset "examples/studio/assets/garden.svg" "image/svg+xml")
    (some #{p} ["/inter-400.woff2" "/inter-600.woff2" "/ibm-plex-mono-400.woff2" "/newsreader-500.woff2" "/newsreader-italic-400.woff2"])
    (asset (str "priv/lib/live/edit/assets/fonts" p) "font/woff2")
    :else nil))
;; Explicit refresh only. Never execute the draft, read a requested path,
;; persist the catalog or put personal edits in the shared image.
(defn reread [text _viewer _tenant]
  (if (and (string? text) (<= (count text) 32768))
    (let [d (studio/project text) cells (get-in d [:book :cells])]
      (cond
        (> (count cells) 32) {:error :too-large}
        :else (atlas/catalog text d path)))
    {:error :too-large}))
(def server
  (app/mount! {:port (first (ec.str/parse-int (first (ec.sys/argv))))
               :assets assets :queries {"reread" reread}
               :title "Enchant Edit" :style (str (ec.fs/read "priv/lib/loom/motif/notebook.css") (ec.fs/read "examples/studio/desk.css"))
               :storage-key (str "studio-v6-" (:basis data))
               :tenant (fn [_ _] "default") :intents-only? true
               :seed-datoms [[:add :book :catalog data]]
               :view screen :on-event handle
               :client-files ["priv/std/ec/code/experiment.ec" "priv/std/ec/code/change.ec" "priv/std/ec/code/selection.ec"
                              "priv/std/ec/code/rehearsal.ec" "priv/lib/loom/parts/notebook.ec" "priv/lib/loom/motif/notebook.ec" "examples/studio/desk.ec"]}))
(println (:url server))
(loop [] (ec.proc/sleep 500) (recur))
