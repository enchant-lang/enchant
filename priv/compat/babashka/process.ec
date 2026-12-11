;; babashka.process drop-in compatibility shim over native Enchant `ec.sys/cmd` & `ec.sys/shell`.
(ns ^:native babashka.process
  (:require [clojure.string :as str]))

(defn- split-cmd-args [args]
  (if (and (= 1 (count args)) (string? (first args)))
    (vec (remove empty? (ec.str/split (first args) " ")))
    (mapv str args)))

(defn sh
  "Execute a command capturing stdout, returning `{:exit int :out string :err string}`."
  [& raw-args]
  (let [has-opts? (map? (first raw-args))
        opts (if has-opts? (first raw-args) {})
        cmd-parts (split-cmd-args (if has-opts? (rest raw-args) raw-args))
        prog (first cmd-parts)
        cargs (vec (rest cmd-parts))
        [out code] (ec.sys/cmd prog cargs)]
    {:exit code :out (or out "") :err "" :opts opts}))

(defn check
  "Throw if `:exit` of a process result map is non-zero; otherwise return the map."
  [proc-res]
  (if (zero? (or (:exit proc-res) 0))
    proc-res
    (throw (str "babashka.process/check: non-zero exit " (:exit proc-res) " — " (:out proc-res)))))

(defn shell
  "Run a streaming subprocess (inheriting stdio), throwing on non-zero exit unless `:continue true`."
  [& raw-args]
  (let [has-opts? (map? (first raw-args))
        opts (if has-opts? (first raw-args) {})
        cmd-parts (split-cmd-args (if has-opts? (rest raw-args) raw-args))
        prog (first cmd-parts)
        cargs (vec (rest cmd-parts))
        code (ec.sys/shell prog cargs opts)
        res {:exit code :cmd cmd-parts}]
    (if (or (:continue opts) (zero? code))
      res
      (check res))))
