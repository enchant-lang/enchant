(ns replay-test (:require [dev.notebook :as notebook] [editor :as ed]))

;; Compare the public interactive command path with the bounded headless path.
(doseq [script [[:nav/in :nav/next :nav/prev :nav/out]
                [:nav/in :nav/next :struct/raise :hist/undo :hist/redo]
                [:struct/thread :hist/undo :hist/redo]
                [:struct/discard :hist/undo]]]
  (let [source "(f (g x))"
        result (notebook/replay {:id "a" :code source} (mapv #(hash-map :command %) script))
        state (reduce #(ed/handle-event %1 [:ed/run %2]) (ed/init source nil) script)]
    (assert (= :proven (:verdict result)))
    (assert (= (notebook/observe state) (:final result)))))
