(ns trace (:require [ec.code.notebook :as f]))
(ec.sys/load-file "prototypes/folio/lesson.ec.org")
(let [[file id & cmds] (ec.sys/argv)
      doc (f/document (ec.io.fs/read (or file "prototypes/folio/journey.ec.org")))
      id (or id "fare") c (f/cell doc id)]
  (if c
    (let [steps (if (seq cmds) (mapv (fn [cmd] {:command (keyword cmd)}) cmds) lesson/lesson)
          run (f/replay c steps)]
      (println (pr-str {:run run :proposal (f/proposal doc id run)}))
      (when (= :refuted (:verdict run)) (ec.sys/exit 1)))
    (do (println "Unknown cell" id) (ec.sys/exit 1))))
