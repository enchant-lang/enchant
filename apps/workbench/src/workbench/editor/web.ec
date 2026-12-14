(ns workbench.editor.web
  (:require [workbench.editor.surface :as surface] [ui.render :as app]
            [workbench.editor.patterns :as appearance] [workbench.editor.desk :as desk]))
(defn screen [ctx] (workbench.editor.desk/view ctx))
(defn handle [kind term val st] (workbench.editor.desk/handle kind term val st))
(defn asset [path mime] {:status 200 :headers {"content-type" mime} :resp-body (ec.io.files/read path)})
(defn assets [_ p]
  (cond
    (= p "/favicon.ico") {:status 204 :resp-body ""}
    (= p "/garden.svg") (asset "examples/studio/assets/garden.svg" "image/svg+xml")
    (some #{p} ["/inter-400.woff2" "/inter-600.woff2" "/ibm-plex-mono-400.woff2" "/newsreader-500.woff2" "/newsreader-italic-400.woff2"])
    (asset (str "apps/workbench/src/live/edit/assets/fonts" p) "font/woff2")
    :else nil))
(defn serve! [data port queries]
  (let [catalog (assoc data :themes appearance/choices :actions surface/actions)
        server
  (app/mount! {:port port
               :assets assets :queries (assoc queries "editor" surface/preview)
               :title "Enchant Edit" :style (str (ec.io.files/read "apps/workbench/src/workbench/editor/notebook.css") (ec.io.files/read "apps/workbench/src/workbench/editor/desk.css")
                    (appearance/sheet) (ec.io.files/read "apps/workbench/src/workbench/editor/editor.css"))
               :storage-key (str "edit-v8-" (:file data) "-" (:basis data))
               :tenant (fn [_ _] "default") :intents-only? true
               :seed-datoms [[:add :book :catalog catalog]]
               :view screen :on-event handle
               :client-files ["apps/workbench/src/workbench/editor/experiment.ec" "packages/dev/src/dev/source/change.ec" "packages/dev/src/dev/source/selection.ec"
                              "packages/dev/src/dev/source/flow.ec" "apps/workbench/src/workbench/editor/rehearsal.ec" "apps/workbench/src/workbench/notebook/components.ec" "apps/workbench/src/workbench/notebook/patterns.ec" "apps/workbench/src/workbench/workspace/patterns.ec" "apps/workbench/src/workbench/editor/desk.ec"]})]
    (println (:url server))
    (loop [] (ec.system.process/sleep 500) (recur))))

(defn file! [path port]
  (serve! (surface/plain (ec.io.files/read path) path) port {}))
