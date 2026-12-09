;; ecinit/ecps.ec — Cgroup-aware process tree viewer in pure Enchant.
;; Replaces systemd-cgls + pstree with live cgroup v2 RAM/PIDs accounting.
(ns ecinit.ps
  (:require [clojure.string :as str]))


(defn to-int [s]
  (let [v (try (read-string (str/trim (str s))) (catch e nil))]
    (when (number? v) v)))

(defn cg-root [] (or (ec.sys/env "ECINIT_CGROUP") "/sys/fs/cgroup/ecinit"))

(def C-RESET "\u001b[0m")
(def C-BOLD "\u001b[1m")
(def C-DIM "\u001b[2m")
(def C-PURPLE "\u001b[38;5;177m")
(def C-CYAN "\u001b[38;5;81m")
(def C-GREEN "\u001b[38;5;77m")

(defn read-trim [p]
  (try (str/trim (ec.fs/read p)) (catch e nil)))

(defn fmt-bytes [b]
  (cond
    (nil? b) "-"
    (>= b 1048576) (str (quot b 1048576) "M")
    (>= b 1024) (str (quot b 1024) "K")
    :else (str b "B")))

(defn proc-cmd [pid]
  (let [raw (try (ec.fs/read (str "/proc/" pid "/cmdline")) (catch e ""))]
    (if (str/blank? raw)
      (str "[" (or (read-trim (str "/proc/" pid "/comm")) "?") "]")
      (str/trim (str/replace raw "\u0000" " ")))))

(defn main []
  (println (str C-PURPLE C-BOLD "✦ ecps — ecinit cgroup tree (" (cg-root) ")" C-RESET))
  (if-not (ec.fs/exists? (cg-root))
    (println "  (cgroups not mounted)")
    (let [dirs (sort (filter #(ec.fs/dir? (str (cg-root) "/" %)) (ec.fs/ls (cg-root))))]
      (doseq [d dirs]
        (let [cg (str (cg-root) "/" d)
              mem-c (some-> (read-trim (str cg "/memory.current")) to-int)
              mem-m (or (read-trim (str cg "/memory.max")) "max")
              pids (->> (try (ec.fs/read-lines (str cg "/cgroup.procs")) (catch e []))
                        (map str/trim) (remove str/blank?) (keep to-int) sort)]
          (println (str C-CYAN "├─ " C-BOLD d C-RESET
                        C-DIM "  [ram " (fmt-bytes mem-c) "/" mem-m "  pids " (count pids) "]" C-RESET))
          (doseq [[idx pid] (map-indexed vector pids)]
            (let [branch (if (= idx (dec (count pids))) "│  └─ " "│  ├─ ")]
              (println (str C-DIM branch C-RESET C-GREEN pid C-RESET " " (proc-cmd pid))))))))))
