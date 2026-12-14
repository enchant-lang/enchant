(ns dev.install (:require [clojure.string :as s]))

(defn- sibling-share [dir]
  (when (and dir (re-find #"/bin/?$" dir))
    (s/replace dir #"/bin/?$" "/share")))

(defn plan
  "Resolve the destination without touching the filesystem. Flat --dir is binary-only."
  [{:keys [dir prefix install-dir xdg-bin xdg-data home]}]
  (let [local (when home (str home "/.local"))
        bin (or dir (when prefix (str prefix "/bin"))
                install-dir xdg-bin (when local (str local "/bin")))
        share (cond
                prefix (str prefix "/share")
                dir (sibling-share dir)
                :else (or xdg-data (sibling-share install-dir)
                          (when local (str local "/share"))))]
    (assert bin "Set HOME or pass --dir or --prefix")
    {:bin bin :share share :man (when share (str share "/man/man1/ec.1"))}))

(defn- setting [key]
  (let [v (s/trim (or (ec.sys/env key) ""))]
    (when (seq v) v)))

(defn destinations [dir prefix]
  (plan {:dir dir :prefix prefix
         :install-dir (setting "ENCHANT_INSTALL_DIR")
         :xdg-bin (setting "XDG_BIN_HOME") :xdg-data (setting "XDG_DATA_HOME")
         :home (setting "HOME")}))
