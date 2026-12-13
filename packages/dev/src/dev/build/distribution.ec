(ns dev.build.distribution)

(defn packages
  "Resolve a distribution in manifest order, visiting each package once."
  [profile profiles load-package]
  (let [roots (get profiles profile)]
    (assert (seq roots) (str "Unknown or empty distribution " profile))
    (loop [pending roots seen #{} ordered []]
      (if (empty? pending)
        ordered
        (let [id (first pending)]
          (if (contains? seen id)
            (recur (rest pending) seen ordered)
            (let [manifest (load-package id)
                  deps (sort (map str (keys (:deps manifest))))]
              (assert (= id (:name manifest)) (str "Wrong package identity for " id))
              (assert (= ["src"] (:paths manifest)) (str "Expected src root for " id))
              (doseq [[dep spec] (:deps manifest)]
                (assert (= (str "../" dep) (:local/root spec))
                        (str "Inconsistent local dependency " id " -> " dep)))
              (recur (concat (rest pending) deps) (conj seen id) (conj ordered id)))))))))
