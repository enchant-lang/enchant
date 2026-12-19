(ns dev.build.nix
  (:require [clojure.string :as str]
            [dev.build.nix.data :as data]
            [dev.build.nix.drv :as drv]
            [dev.build.nix.host :as host]))

(defn build-args
  "Build a flake installable, or an attribute from a Nix file with :file."
  [target opts]
  (when (or (not (string? target)) (= "" target) (str/starts-with? target "-"))
    (throw (ex-info "Expected a Nix installable or attribute" {:target target})))
  (let [args ["--extra-experimental-features" "nix-command flakes" "build"
              "--no-link" "--print-out-paths"]
        args (if (:offline opts) (conj args "--offline") args)
        args (if (:file opts) (conj args "--file" (:file opts)) args)]
    (conj args target)))

(defn build!
  "Ask Nix to realise a target. Return store paths or throw with build diagnostics.
   Options include :cd, :file and :offline. No result symlink is created."
  [target opts]
  (let [args (build-args target opts)
        [out status] (ec.sys/cmd "nix" args {:cd (:cd opts) :stderr_to_stdout true})
        paths (filter #(str/starts-with? % "/nix/store/") (str/split-lines out))]
    (when (or (not (zero? status)) (empty? paths))
      (throw (ex-info (str "Nix build failed for " target "\n" out)
                      {:target target :status status})))
    (vec paths)))

(defn emit
  "Compile literal data to Nix. Never interpret strings as Nix expressions."
  [value]
  (data/emit value))

(defn compile-file
  "Read exactly one data form. Do not execute the input as an Enchant program."
  [path]
  (let [forms (read-string (str "[\n" (ec.io.files/read path) "\n]"))]
    (when-not (= 1 (count forms)) (throw "Expected one declarative value"))
    (emit (first forms))))

(defn compile-host [path]
  (let [spec (host/load-host-spec path)
        errors (host/verify-host spec)]
    (when (seq errors) (throw (str/join "\n" errors)))
    (host/emit-nixos-module spec (str/replace path #"[\r\n]" " "))))

(defn compile-drv [path]
  (let [spec (host/load-host-spec path)]
    (drv/emit-drv-file spec (str/replace path #"[\r\n]" " "))))

(defn verify-fleet-file [path]
  (let [spec (host/load-host-spec path)
        errors (host/verify-fleet spec)]
    (when (seq errors) (throw (str/join "\n" errors)))
    {:ok true
     :fleet (:fleet spec)
     :hosts (vec (sort (keys (:hosts spec))))
     :derivations (vec (sort (map name (keys (:derivations spec)))))}))

(defn compile-fleet-host [path host-name]
  (let [spec (host/load-host-spec path)]
    (host/emit-fleet-host spec host-name (str/replace path #"[\r\n]" " "))))

(defn compile-fleet-drvs [path]
  (let [spec (host/load-host-spec path)]
    (host/emit-fleet-drvs spec (str/replace path #"[\r\n]" " "))))
