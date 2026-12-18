;; Pure-Enchant `clojure.java.shell` implementation backed by `ec.sys/exec`.

(ns ^:native clojure.java.shell)

(def ^:dynamic *sh-dir* nil)
(def ^:dynamic *sh-env* nil)

(defn sh
  "Passes the given strings to OS process execution and returns {:exit :out :err}."
  [& args]
  (let [cmd (vec (take-while string? args))
        prog (first cmd)
        argv (vec (rest cmd))
        res (ec.sys/cmd prog argv)]
    (cond
      (vector? res)
      {:exit (or (nth res 1) 0)
       :out (or (nth res 0) "")
       :err ""}
      (map? res)
      {:exit (or (:exit res) (:status res) 0)
       :out (or (:out res) (:stdout res) "")
       :err (or (:err res) (:stderr res) "")}
      :else
      {:exit 0 :out (str res) :err ""})))
