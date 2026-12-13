(ns ec.dev.build.nix
  (:require [clojure.string :as str]))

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
