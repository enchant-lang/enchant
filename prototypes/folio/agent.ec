(ns agent (:require [ec.code.notebook :as book] [ec.code.workspace :as w]
                    [ec.code.witness :as witness] [ec.display.org :as org]))
;; argv carries only paths, operation names, IDs and a reviewed basis.
;; No eval or dynamically resolved function names.
(let [[verb path arg & ids] (ec.sys/argv)
      src (ec.io.fs/read (or path "prototypes/folio/journey.ec.org"))
      doc (book/document src)
      request (fn [item]
                (let [[id op] (ec.str/split item "/") c (book/cell doc id)]
                  {:address (w/address c) :op (keyword op)}))
      result (case verb
               "context" (if (book/cell doc arg) (w/context doc arg 4096) {:error :missing})
               "commands" (w/choices doc (w/address (book/cell doc arg)))
               "learn" (w/learn doc (w/address (book/cell doc arg)) (ec.io.fs/read (first ids)))
               "find" (w/opportunities doc (keyword arg))
               "check" (witness/run doc)
               "trial" (dissoc (w/trial src (mapv request (cons arg ids))) :source)
               "promote" (w/promote! path arg (mapv request ids))
               {:basis (org/basis src) :commands w/commands
                :cells (mapv #(select-keys % [:id :defs :balanced? :frozen?]) (:cells doc))})]
  (println (pr-str result))
  (when (or (:error result) (and (= verb "check") (some #(not= :proven (:verdict %)) result)))
    (ec.sys/exit 1)))
