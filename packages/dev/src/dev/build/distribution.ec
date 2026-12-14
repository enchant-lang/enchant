(ns dev.build.distribution)

(defn- visit [load-package stack result id]
  (assert (not (contains? stack id)) (str "Cyclic package dependency at " id))
  (if (contains? (:seen result) id)
    result
    (let [manifest (load-package id)
          deps (sort (map str (keys (:deps manifest))))]
      (assert (= id (:name manifest)) (str "Wrong package identity for " id))
      (assert (= ["src"] (:paths manifest)) (str "Expected src root for " id))
      (doseq [[dep spec] (:deps manifest)]
        (assert (= (str "../" dep) (:local/root spec))
                (str "Inconsistent local dependency " id " -> " dep)))
      (reduce (fn [state child] (visit load-package (conj stack id) state child))
              {:seen (conj (:seen result) id) :ordered (conj (:ordered result) id)}
              deps))))

(defn packages
  "Walk roots in manifest order and dependencies by name. Reject cycles."
  [profile profiles load-package]
  (let [roots (get profiles profile)]
    (assert (seq roots) (str "Unknown or empty distribution " profile))
    (:ordered (reduce (fn [state id] (visit load-package #{} state id))
                      {:seen #{} :ordered []} roots))))

(defn sources
  "Paths relative to src. A full distribution includes every provider."
  [profile manifest]
  (let [paths (get (:install manifest) profile ["."])]
    (assert (seq paths) (str "No sources for " (:name manifest)))
    (doseq [path paths]
      (assert (or (= path ".")
                  (and (re-matches #"[a-zA-Z0-9_][a-zA-Z0-9_./-]*" path)
                       (not (re-find #"\.\." path))))
              (str "Invalid source path " path)))
    paths))
