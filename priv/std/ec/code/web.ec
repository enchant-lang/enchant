(ns ec.code.web
  (:require [ec.code.surface :as surface] [ec.ui.app :as app]
            [loom.motif.editor :as appearance] [ec.code.desk :as desk]))
(defn screen [ctx] (ec.code.desk/view ctx))
(defn handle [kind term val st] (ec.code.desk/handle kind term val st))
(defn asset [path mime] {:status 200 :headers {"content-type" mime} :resp-body (ec.fs/read path)})
(defn assets [_ p]
  (cond
    (= p "/favicon.ico") {:status 204 :resp-body ""}
    (= p "/garden.svg") (asset "examples/studio/assets/garden.svg" "image/svg+xml")
    (some #{p} ["/inter-400.woff2" "/inter-600.woff2" "/ibm-plex-mono-400.woff2" "/newsreader-500.woff2" "/newsreader-italic-400.woff2"])
    (asset (str "priv/lib/live/edit/assets/fonts" p) "font/woff2")
    :else nil))
(defn serve! [data port queries]
  (let [catalog (assoc data :themes appearance/choices :actions surface/actions)
        server
  (app/mount! {:port port
               :assets assets :queries (assoc queries "editor" surface/preview)
               :title "Enchant Edit" :style (str (ec.fs/read "priv/lib/loom/motif/notebook.css") (ec.fs/read "priv/lib/loom/motif/desk.css")
                    (appearance/sheet) (ec.fs/read "priv/lib/loom/motif/editor.css"))
               :storage-key (str "edit-v8-" (:file data) "-" (:basis data))
               :tenant (fn [_ _] "default") :intents-only? true
               :seed-datoms [[:add :book :catalog catalog]]
               :view screen :on-event handle
               :client-files ["priv/std/ec/code/experiment.ec" "priv/std/ec/code/change.ec" "priv/std/ec/code/selection.ec"
                              "priv/std/ec/code/flow.ec" "priv/std/ec/code/rehearsal.ec" "priv/lib/loom/parts/notebook.ec" "priv/lib/loom/motif/notebook.ec" "priv/lib/loom/motif/workspace.ec" "priv/std/ec/code/desk.ec"]})]
    (println (:url server))
    (loop [] (ec.proc/sleep 500) (recur))))

(defn file! [path port]
  (serve! (surface/plain (ec.fs/read path) path) port {}))
