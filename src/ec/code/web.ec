(ns ec.code.web
  (:require [ec.code.surface :as surface] [ec.display :as app]
            [ui.patterns.editor :as appearance] [ec.code.desk :as desk]))
(defn screen [ctx] (ec.code.desk/view ctx))
(defn handle [kind term val st] (ec.code.desk/handle kind term val st))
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
               :title "Enchant Edit" :style (str (ec.io.fs/read "packages/ui/src/ui/patterns/notebook.css") (ec.io.fs/read "packages/ui/src/ui/patterns/desk.css")
                    (appearance/sheet) (ec.io.fs/read "packages/ui/src/ui/patterns/editor.css"))
               :storage-key (str "edit-v8-" (:file data) "-" (:basis data))
               :tenant (fn [_ _] "default") :intents-only? true
               :seed-datoms [[:add :book :catalog catalog]]
               :view screen :on-event handle
               :client-files ["src/ec/code/experiment.ec" "src/ec/code/change.ec" "src/ec/code/selection.ec"
                              "src/ec/code/flow.ec" "src/ec/code/rehearsal.ec" "packages/ui/src/ui/components/notebook.ec" "packages/ui/src/ui/patterns/notebook.ec" "packages/ui/src/ui/patterns/workspace.ec" "src/ec/code/desk.ec"]})]
    (println (:url server))
    (loop [] (ec.runtime.process/sleep 500) (recur))))

(defn file! [path port]
  (serve! (surface/plain (ec.io.fs/read path) path) port {}))
