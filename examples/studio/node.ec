(ns studio.node (:require [studio.atlas :as atlas] [studio.document :as studio]
                         [workbench.editor.web :as web] [workbench.editor.surface :as surface] [clojure.string :as str]))
(def path (or (ec.sys/env "FOLIO_FILE") "examples/studio/garden.ec.org"))
;; Explicit refresh only. Never execute the draft, read a requested path,
;; persist the catalog or put personal edits in the shared image.
(defn reread [text _viewer _tenant]
  (if (and (string? text) (<= (count text) 32768))
    (let [d (studio/project text) cells (get-in d [:book :cells])]
      (cond
        (> (count cells) 32) {:error :too-large}
        :else (atlas/catalog text d path)))
    {:error :too-large}))
(let [port (first (ec.str/parse-int (first (ec.sys/argv))))]
  (if (str/ends-with? path ".org")
    (let [source (ec.io.files/read path)
          book (atlas/catalog source (studio/project source) path)
          sample "examples/enchant_edit/pricing.ec"]
      (web/serve! (if (= path "examples/studio/garden.ec.org")
                    (assoc book :sample (surface/plain (ec.io.files/read sample) sample)) book) port {"reread" reread}))
    (web/file! path port)))
