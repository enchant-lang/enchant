(ns editor.web
  (:require [editor.internal.paths :as paths] [editor.internal.surface :as surface] [ui.render :as app]
            [editor.internal.appearance :as appearance] [editor.workspace :as desk]))
(defn screen [ctx] (editor.workspace/view ctx))
(defn handle [kind term val st] (editor.workspace/handle kind term val st))
(defn asset [path mime] {:status 200 :headers {"content-type" mime} :resp-body (ec.io.files/read path)})
(defn assets [_ p]
  (cond
    (= p "/favicon.ico") {:status 204 :resp-body ""}
    (= p "/garden.svg") (asset (paths/resolve-file "assets/garden.svg") "image/svg+xml")
    (some #{p} ["/inter-400.woff2" "/inter-600.woff2" "/ibm-plex-mono-400.woff2" "/newsreader-500.woff2" "/newsreader-italic-400.woff2"])
    (asset (app/resolve-asset (str "packages/ui/src/ui/edit/assets/fonts" p)) "font/woff2")
    :else nil))
(defn serve! [data port queries]
  (let [catalog (assoc data :themes appearance/choices :actions surface/actions)
        server
  (app/mount! {:port port
               :assets assets :queries (assoc queries "editor" surface/preview)
               :title "Enchant Edit" :style (str (ec.io.files/read (paths/resolve-file "assets/notebook.css")) (ec.io.files/read (paths/resolve-file "assets/desk.css"))
                    (appearance/sheet) (ec.io.files/read (paths/resolve-file "assets/editor.css")))
               :storage-key (str "edit-v8-" (:file data) "-" (:basis data))
               :tenant (fn [_ _] "default") :intents-only? true
               :seed-datoms [[:add :book :catalog catalog]]
               :view screen :on-event handle
               :client-files ["packages/dev/src/dev/notebook/evaluation.ec" "packages/dev/src/dev/source/change.ec" "packages/dev/src/dev/source/selection.ec"
                              "packages/dev/src/dev/source/flow.ec" "packages/dev/src/dev/source/rehearsal.ec" (paths/resolve-file "src/editor/notebook/components.ec") (paths/resolve-file "src/editor/notebook/patterns.ec") (paths/resolve-file "src/editor/workspace/patterns.ec") (paths/resolve-file "src/editor/workspace.ec")]})]
    (println (:url server))
    (loop [] (ec.system.process/sleep 500) (recur))))

(defn file! [path port]
  (serve! (surface/plain (ec.io.files/read path) path) port {}))
