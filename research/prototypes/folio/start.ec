(ns folio-app (:require [lab :as lab] [ui.render.portable :as portable]))
(defn asset [path mime]
  {:status 200 :headers {"content-type" mime "cache-control" "no-cache"}
   :resp-body (ec.io.fs/read path)})
(def wasm (delay (asset "priv/assets/enchant-browser.wasm" "application/wasm")))
(defn serve [conn]
  (case (:path conn)
    "/__folio/editor.css" (asset "prototypes/folio/editor.css" "text/css")
    "/__folio/client.js" (asset "prototypes/folio/client.js" "text/javascript")
    "/__folio/walk.ec" (asset "src/ec/dev/source/selection.ec" "text/plain")
    "/__folio/enchant-browser.wasm" (force wasm)
    nil))
(portable/run! (lab/spec)
  (assoc (portable/parse-cli-args (ec.sys/argv)) :http serve
         :new-view (fn [] (assoc (dissoc (lab/spec) :state-atom) :state (lab/fresh)))))
