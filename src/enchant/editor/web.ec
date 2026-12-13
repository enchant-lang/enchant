(ns enchant.editor.web
  (:require [enchant.editor.surface :as surface] [ui.render :as app]
            [enchant.editor.patterns :as appearance] [enchant.editor.desk :as desk]))
(defn screen [ctx] (enchant.editor.desk/view ctx))
(defn handle [kind term val st] (enchant.editor.desk/handle kind term val st))
(defn asset [path mime] {:status 200 :headers {"content-type" mime} :resp-body (ec.io.fs/read path)})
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
               :title "Enchant Edit" :style (str (ec.io.fs/read "src/enchant/editor/notebook.css") (ec.io.fs/read "src/enchant/editor/desk.css")
                    (appearance/sheet) (ec.io.fs/read "src/enchant/editor/editor.css"))
               :storage-key (str "edit-v8-" (:file data) "-" (:basis data))
               :tenant (fn [_ _] "default") :intents-only? true
               :seed-datoms [[:add :book :catalog catalog]]
               :view screen :on-event handle
               :client-files ["src/enchant/editor/experiment.ec" "src/ec/dev/source/change.ec" "src/ec/dev/source/selection.ec"
                              "src/ec/dev/source/flow.ec" "src/enchant/editor/rehearsal.ec" "src/enchant/notebook/components.ec" "src/enchant/notebook/patterns.ec" "src/enchant/workspace/patterns.ec" "src/enchant/editor/desk.ec"]})]
    (println (:url server))
    (loop [] (ec.runtime.process/sleep 500) (recur))))

(defn file! [path port]
  (serve! (surface/plain (ec.io.fs/read path) path) port {}))
