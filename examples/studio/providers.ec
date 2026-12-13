;; Build a native source bundle from trusted sibling checkouts. Only read
;; library definitions here. An opened document never enters the compiler.
(ns studio.providers (:require [dev.source.syntax :as sx] [clojure.string :as str]))
(def out ".local/studio")
(def needed #{"bsize" "bpart" "leading-ws-re" "trailing-ws-re" "leading-ws-bytes"
              "trailing-ws-bytes" "split-unescaped-pipes" "span-pipe-row"
              "attr-pair-re" "span-header-attrs" "check-item-re" "span-checkbox"})
(def tree (sx/read-tree (ec.io.files/read (str (ec.sys/env "TEAM_ROOT") "/src/machine/spanned.bl"))))
(def forms (vec (for [i (sx/forms tree 0) :let [n (sx/def-name tree i)]
                      :when (contains? needed n)] [n (sx/text tree i)])))
(when-not (= needed (set (map first forms))) (throw (str "Check machine.spanned exports " (map first forms))))
(ec.io.files/write (str out "/studio/spanned.ec")
  (str "(ns studio.spanned)\n" (str/join "\n" (map second forms))))
;; Native core split treats a regex as a literal. Keep Omega's grammar
;; and explicitly select its regex-aware provider for these two calls.
(ec.io.files/write (str out "/omega/org_heading_model.bl")
 (-> (ec.io.files/read (str (ec.sys/env "OMEGA_ROOT") "/src/omega/org_heading_model.bl"))
     (str/replace "(split (trim declaration)" "(clojure.string/split (trim declaration)")
     (str/replace "(split body " "(clojure.string/split body ")))
