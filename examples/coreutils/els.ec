;; examples/coreutils/els.ec — Pure-Enchant + Loom `ls` coreutil.
;; Compile to a ~1 ms standalone binary:
;;   ec image build --standalone examples/coreutils/els.ec --root=coreutils.els/main -o els
(ns coreutils.els
  (:require [ui.render.engine.surface.targets :as tui]))

(defn fmt-mode [m]
  (str (if (pos? (bit-and m 256)) "r" "-")
       (if (pos? (bit-and m 128)) "w" "-")
       (if (pos? (bit-and m 64))  "x" "-")
       (if (pos? (bit-and m 32))  "r" "-")
       (if (pos? (bit-and m 16))  "w" "-")
       (if (pos? (bit-and m 8))   "x" "-")
       (if (pos? (bit-and m 4))   "r" "-")
       (if (pos? (bit-and m 2))   "w" "-")
       (if (pos? (bit-and m 1))   "x" "-")))

(defn fmt-size [n]
  (cond
    (>= n 1048576) (str (quot n 1048576) "M")
    (>= n 1024)    (str (quot n 1024) "K")
    :else          (str n "B")))

(defn list-view [dir opts]
  (let [[status entries] (ec.io.files/ls-stat dir {:all (boolean (:all? opts))})
        sorted (if (= :size (:sort opts))
                 (sort-by :size entries)
                 (sort-by :name entries))]
    (if (not= status :ok)
      [:div {:look {:tone :danger}} (str "els: cannot access " dir)]
      [:div {:look [:stack]}
       (for [e sorted]
         (let [dir? (= :directory (:type e))
               [_ dt] (ec.core.time/from-unix (:mtime e))
               ts (let [r (ec.core.time/strftime dt "%Y-%m-%d %H:%M")]
                    (if (vector? r) (second r) (str r)))
               nm (if dir? (str (:name e) "/") (:name e))]
           (if (:long? opts)
             [:row {:look [:row :gap :tight]}
              [:span {:look {:ink :muted} :width 10} (fmt-mode (:mode e))]
              [:span {:look {:type :mono :tone :success} :width 7 :align :right} (fmt-size (:size e))]
              [:span {:look {:ink :muted} :width 17} ts]
              [:span {:look (if dir? {:type :heading :tone :info} {:tone :neutral})} nm]]
             [:span {:look (if dir? {:type :heading :tone :info} {:tone :neutral})} nm])))])))

(defn main []
  (let [argv (ec.sys/argv)
        long? (some #(or (= % "-l") (= % "-la") (= % "-lah") (= % "-laS")) argv)
        all?  (some #(or (= % "-a") (= % "-la") (= % "-lah") (= % "-laS")) argv)
        sort-k (if (some #(= % "-laS") argv) :size :name)
        dir (or (first (remove #(ec.str/starts-with? % "-") argv)) ".")]
    (tui/print-tui! (list-view dir {:long? long? :all? all? :sort sort-k})
                    {:palette :workstation})))
