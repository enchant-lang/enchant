;; ecinit/ecps.ec — Cgroup-aware process tree viewer in pure Enchant + Loom TUI.
;; Replaces systemd-cgls + pstree with live cgroup v2 RAM/PIDs accounting.
(ns systools.ps
  (:require [clojure.string :as str]
            [ui.render.engine.surface.targets :as tui]))

(defn to-int [s]
  (let [v (try (read-string (str/trim (str s))) (catch e nil))]
    (when (number? v) v)))

(defn cg-root [] (or (ec.sys/env "ECINIT_CGROUP") "/sys/fs/cgroup/ecinit"))

(defn read-trim [p]
  (try (str/trim (ec.io.files/read p)) (catch e nil)))

(defn fmt-bytes [b]
  (cond
    (nil? b) "-"
    (>= b 1048576) (str (quot b 1048576) "M")
    (>= b 1024) (str (quot b 1024) "K")
    :else (str b "B")))

(defn proc-cmd [pid]
  (let [raw (try (ec.io.files/read (str "/proc/" pid "/cmdline")) (catch e ""))]
    (if (str/blank? raw)
      (str "[" (or (read-trim (str "/proc/" pid "/comm")) "?") "]")
      (str/trim (str/replace raw "\u0000" " ")))))

(defn tree-view []
  (let [root (cg-root)]
    [:div {:look [:stack]}
     [:div {:look {:type :title :tone :accent}}
      (str "✦ ecps — ecinit cgroup tree (" root ")")]
     (if-not (ec.io.files/exists? root)
       [:div {:look {:ink :muted}} "  (cgroups not mounted)"]
       (let [dirs (sort (filter #(ec.io.files/dir? (str root "/" %)) (ec.io.files/ls root)))]
         [:div {:look [:stack]}
          (for [d dirs]
            (let [cg (str root "/" d)
                  mem-c (some-> (read-trim (str cg "/memory.current")) to-int)
                  mem-m (or (read-trim (str cg "/memory.max")) "max")
                  pids (->> (try (ec.io.files/read-lines (str cg "/cgroup.procs")) (catch e []))
                            (map str/trim) (remove str/blank?) (keep to-int) sort)]
              [:div {:look [:stack]}
               [:row {:look [:row :gap :none]}
                [:span {:look {:tone :info}} "├─ "]
                [:span {:look {:type :heading :tone :info}} d]
                [:span {:look {:ink :muted}}
                 (str "  [ram " (fmt-bytes mem-c) "/" mem-m "  pids " (count pids) "]")]]
               (for [[idx pid] (map-indexed vector pids)]
                 (let [branch (if (= idx (dec (count pids))) "│  └─ " "│  ├─ ")]
                   [:row {:look [:row :gap :none]}
                    [:span {:look {:ink :muted}} branch]
                    [:span {:look {:type :mono :tone :success}} (str pid)]
                    [:span (str " " (proc-cmd pid))]]))]))]))]))

(defn main []
  (println (tui/render-tui (tree-view))))
