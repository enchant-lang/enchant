(ns ec.dev.build
  "Build Enchant packages and ECVM guest assets from the project root."
  (:require [ec.dev.build.nix :as nix]))

(defn target
  "Resolve a package keyword or explicit flake installable into a Nix request."
  [package]
  (let [id (if (keyword? package) (name package) package)
        attrs (get {"ecvm" ["kernel" "busybox"] "ecvm-kernel" ["kernel"]
                    "ecvm-busybox" ["busybox"]} id)]
    (if attrs
      (mapv (fn [attr] [attr {:file "enchant-native/init/ecvm/guest"}]) attrs)
      [[(if (keyword? package) (str ".#" id) id) {}]])))

(defn package!
  "Realise a target such as :enchant, :ecvm or a flake installable. Return store paths."
  ([package] (package! package {}))
  ([package opts]
   (reduce (fn [paths [attr request]]
             (into paths (nix/build! attr (merge opts request))))
           [] (target package))))
