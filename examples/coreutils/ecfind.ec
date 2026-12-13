;; examples/coreutils/ecfind.ec — Parallel pure-Enchant + Loom recursive file finder.
;; Compile to a ~1 ms standalone binary:
;;   ec image build --standalone examples/coreutils/ecfind.ec --root=coreutils.ecfind/main -o ecfind
(ns coreutils.ecfind
  (:require [ui.render.engine.surface.targets :as tui]
            [ec.dev.build.tasks :as tasks]))

(defn find-files [root ext-filter]
  (let [all (tasks/scan-tree-stat root)]
    (if ext-filter
      (filterv #(ec.str/ends-with? (:name %) ext-filter) all)
      all)))

(defn main []
  (let [argv (ec.sys/argv)
        root (or (first argv) ".")
        ext  (second argv)
        hits (find-files root ext)]
    (tui/print-tui!
      [:div {:look [:stack]}
       (for [h hits]
         [:row {:look [:row :gap :tight]}
          [:span {:look {:type :mono :tone :info}} (:path h)]
          [:span {:look {:ink :muted}} (str "(" (:size h) " B)")]])]
      {:palette :workstation})))
