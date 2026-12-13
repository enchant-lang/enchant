;; examples/coreutils/ecgrep.ec — Pure-Enchant + Loom fast recursive grep.
;; Install to ~/.local/bin/ecgrep in one command:
;;   ec install --verify examples/coreutils/ecgrep.ec
(ns coreutils.ecgrep
  (:require [ec.dev.build.tasks :as tasks]
            [ui.render.engine.surface.targets :as tui]))

(defn grep-file [path needle]
  (let [content (ec.io.fs/read path)]
    (if (and (string? content) (ec.str/contains? content needle))
      (let [lines (ec.str/split content "\n")
            n (count lines)]
        (loop [i 0 acc []]
          (if (>= i n)
            acc
            (let [ln (nth lines i)]
              (recur (inc i)
                     (if (ec.str/contains? ln needle)
                       (conj acc {:path path :line (inc i) :text ln})
                       acc))))))
      [])))

(defn grep-tree [root needle ext]
  (let [entries (tasks/scan-tree-stat root)
        files (if ext
                (filterv #(ec.str/ends-with? (:name %) ext) entries)
                entries)]
    (reduce (fn [acc e]
              (into acc (grep-file (:path e) needle)))
            []
            files)))

(defn matches-view [hits]
  [:div {:look [:stack]}
   (for [h hits]
     [:row {:look [:row :gap :tight]}
      [:span {:look {:type :mono :tone :info}} (:path h)]
      [:span {:look {:tone :warning}} (str ":" (:line h) ":")]
      [:span {} (:text h)]])])

(defn main []
  (let [argv (ec.sys/argv)
        needle (first argv)
        root (or (second argv) ".")
        ext (nth argv 2 nil)]
    (if (nil? needle)
      (println "usage: ecgrep <pattern> [dir] [ext]")
      (let [hits (grep-tree root needle ext)]
        (when (seq hits)
          (tui/print-tui! (matches-view hits) {:palette :workstation}))))))
