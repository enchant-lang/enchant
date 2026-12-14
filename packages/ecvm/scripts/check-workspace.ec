(ns ecvm.workspace-test
  (:require [ecvm.guest.workspace :as workspace]))

(defn api [op fields] (workspace/api (assoc fields :op op)))
(def request {:request "test-workspace" :task "cat original.txt" :packages ["coreutils"]})
(def ids (api "launch" request))
(assert (= 1 (count ids)))
(assert (= ids (api "launch" request)))
(def id (first ids))
(workspace/wait-for 180
  (fn []
    (let [row (first (api "list" {}))]
      (when (= "failed" (get row "state")) (throw (get row "output")))
      (when (= "ready" (get row "state"))
        (assert (= "alpha\n" (get row "output"))) true))))
(assert (= 0 (get (api "exec" {:id id :cmd "echo beta > next.txt"}) "exit")))
(assert (= "beta\n" (get (api "exec" {:id id :cmd "cat next.txt"}) "output")))
(api "kill" {:id id})
(assert (empty? (api "list" {})))
(println "PASS private native workspace, idempotent launch and persistent guest")
