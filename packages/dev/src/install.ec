(ns dev.install (:require [clojure.string :as s]))

(defn- sibling-share [dir]
  (when (and dir (re-find #"/bin/?$" dir))
    (s/replace dir #"/bin/?$" "/share")))

(defn- paths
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

(defn plan
  "Inspect installation destinations. Pass explicit environment keys for reproducible plans."
  [opts]
  (paths (if (some #(contains? opts %) [:home :install-dir :xdg-bin :xdg-data])
           opts
           (merge opts {:install-dir (setting "ENCHANT_INSTALL_DIR")
                        :xdg-bin (setting "XDG_BIN_HOME") :xdg-data (setting "XDG_DATA_HOME")
                        :home (setting "HOME")}))))

(defn destinations [dir prefix]
  (plan {:dir dir :prefix prefix}))

(defn install-args
  "Build an argv vector without invoking a shell. The target is :self or a source path."
  [{:keys [target name dir prefix no-build no-man]}]
  (assert (or (= target :self)
              (and (string? target) (seq target) (not (s/starts-with? target "-"))))
          "Expected :self or an explicit application path")
  (vec (concat ["install" "--json"]
               (when name ["--name" name])
               (when dir ["--dir" dir])
               (when prefix ["--prefix" prefix])
               (when no-build ["--no-build"])
               (when no-man ["--no-man"])
               [(if (= target :self) "--self" target)])))

(defn install!
  "Run the native installer and return its JSON receipt. Pass :ec to choose an executable."
  [opts]
  (let [ec (or (:ec opts) (setting "ENCHANT_NATIVE_BIN") "ec")
        [out status] (ec.sys/cmd ec (install-args opts) {})]
    (when-not (zero? status)
      (throw (ex-info "Installation failed" {:status status :output out})))
    (ec.data.json/decode out)))

(defn receipt
  "Format the self-install result for command-line callers."
  [json? binary version path share man bytes in-path? ms]
  (if json?
    (ec.data.json/encode {:ok true :mode "self" :name binary :version version
                          :bin path :share share :man man :total_bytes bytes
                          :in_path in-path? :build_ms ms})
    (str "installed standalone " binary " " version " -> " path
         " (" bytes " bytes)"
         (when share (str " | share -> " share))
         (when man (str " | man -> " man))
         " | " (long ms) "ms")))
