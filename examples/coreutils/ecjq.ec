;; examples/coreutils/ecjq.ec — Pure-Enchant + Loom JSON/EDN query & projection CLI.
;; Built on `cheshire.core` (`ec.data.json/*`) + Loom rendering.
;; Install to ~/.local/bin/ecjq in one command:
;;   ec install --verify examples/coreutils/ecjq.ec
(ns coreutils.ecjq
  (:require [cheshire.core :as json]
            [ui.render.engine.surface.targets :as tui]))

(defn query-json-str [json-s key-path]
  (let [data (json/parse-string json-s true)]
    (if (or (nil? key-path) (= key-path ".") (= key-path ""))
      data
      (let [parts (filterv #(not= % "") (ec.str/split key-path "."))]
        (reduce (fn [cur seg]
                  (cond
                    (map? cur) (or (get cur (keyword seg)) (get cur seg))
                    (vector? cur) (let [idx (parse-long seg)]
                                    (if (and idx (>= idx 0) (< idx (count cur)))
                                      (nth cur idx)
                                      nil))
                    :else nil))
                data
                parts)))))

(defn result-view [val]
  [:div {:look [:stack]}
   [:span {:look {:type :mono :tone :success}}
    (if (or (map? val) (vector? val))
      (json/generate-string val)
      (str val))]])

(defn main []
  (let [argv (ec.sys/argv)
        q (first argv)
        file-or-json (second argv)]
    (if (nil? q)
      (println "usage: ecjq <dot.path|.> <file.json|inline-json>")
      (let [raw (if (and file-or-json (ec.io.files/exists? file-or-json))
                  (ec.io.files/read file-or-json)
                  (or file-or-json "{}"))
            res (query-json-str raw q)]
        (tui/print-tui! (result-view res) {:palette :workstation})))))
