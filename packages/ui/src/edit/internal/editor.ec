; Public native interop entry. A package can replace any host/UI surface.
(ns ^:js ui.edit.internal.editor
  (:require [ui.edit.session :as session] [ui.edit.standard :as standard]))
(defn api-with [packages]
  #js {:create (fn [snapshot] (session/open packages snapshot))})
(defn api [] (api-with [standard/package]))
(defn install-with
  ([host packages] (install-with host packages "enchanted-document"))
  ([host packages kind]
  (let [host (bl->js host) api (api-with packages)]
    (let [document (.registerRegion js/Live kind
                     (fn [root model services] (.mount host root model services api)))
          source (.registerRegion js/Live (str kind "/source")
                   (fn [root model services] (.mountSourceInput host root model services)))
          form (.registerRegion js/Live (str kind "/form-recovery")
                 (fn [root model services] (.mountFormRecovery host root model services)))]
      (fn [] (document) (source) (form))))))
(defn install [host] (install-with host [standard/package]))
