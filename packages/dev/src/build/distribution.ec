(ns dev.build.distribution)

(defn- visit [load-package stack result id]
  (assert (not (contains? stack id)) (str "Cyclic package dependency at " id))
  (if (contains? (:seen result) id)
    result
    (let [manifest (load-package id)
          deps (sort (map str (keys (:deps manifest))))]
      (assert (= id (:name manifest)) (str "Wrong package identity for " id))
      (assert (contains? #{["src"] ["src" "lib"]} (:paths manifest)) (str "Invalid source roots for " id))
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
  "Paths relative to the package. A full distribution includes every provider."
  [profile manifest]
  (let [paths (get (:install manifest) profile (:paths manifest))]
    (assert (seq paths) (str "No sources for " (:name manifest)))
    (doseq [path paths]
      (assert (and (contains? #{"src" "lib"} (first (split path "/")))
                   (re-matches #"[a-zA-Z0-9_][a-zA-Z0-9_./-]*" path)
                   (not (re-find #"\.\." path)))
              (str "Invalid source path " path)))
    paths))

(defn layout
  "Relative paths copied into share/enchant-native for a distribution."
  [profile profiles load-package]
  (let [ids (packages profile profiles load-package)
        entries (mapcat (fn [id]
                          (map #(str "packages/" id "/" %)
                               (cons "env.ec" (sources profile (load-package id)))))
                        ids)]
    (vec (concat ["runtime/bootstrap"] entries
                 (when (not= profile :minimal)
                   ["apps/editor/src" "apps/editor/assets" "apps/editor/examples"
                    "apps/editor/env.ec" "packages/ui/assets"
                    "packages/logic/assets/lean"])))))
