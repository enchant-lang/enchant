(ns editor.internal.paths
  "Locate application files from a checkout, a standalone editor fork or an installed distribution."
  (:require [ui.render :as render]))

(defn resolve-file [relative]
  (or (when (and (ec.io.files/exists? "src/editor/main.ec")
                 (ec.io.files/exists? relative))
        relative)
      (render/resolve-asset (str "apps/editor/" relative))
      (throw (ex-info "Editor file missing" {:file relative}))))
