(ns agents (:require [ecvm.guest.workspace :as c]))

(defn save! [folder row]
  (let [id (get row "id")
        prefix (str folder "/" (format "%02d" (get row "index")) "-" id)
        patch (when (= "ready" (get row "state")) (c/api {:op "changes" :id id}))
        ok (= 0 (get patch "exit"))]
    (when ok (ec.io.files/write (str prefix ".patch") (get patch "output")))
    (ec.io.files/write (str prefix ".json")
      (ec.data.json/encode (if (and patch (not ok)) (assoc row "patch_error" (get patch "output")) row)))
    (println id (get row "state") (get row "ms") "ms")
    (c/api {:op "kill" :id id})
    (and ok (= 0 (get row "exit")))))

(defn batch [n task folder]
  (let [ids (c/api (merge {:op "launch" :count n} (if task {:task task} {})))
        pending (atom (set ids)) failed (atom [])]
    (c/wait-for 18000
      (fn []
        (doseq [row (c/api {:op "list"})]
          (let [id (get row "id")]
            (when (and (contains? @pending id) (#{"ready" "failed"} (get row "state")))
              (when-not (save! folder row) (swap! failed conj id))
              (swap! pending disj id))))
        (empty? @pending)))
    (when (seq @failed) (throw (str "Failed workers " @failed)))))
