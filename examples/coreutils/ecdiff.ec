;; examples/coreutils/ecdiff.ec — Structural EDN diff + Loom colorized output.
;; Install to ~/.local/bin/ecdiff in one command:
;;   ec install --verify examples/coreutils/ecdiff.ec
(ns coreutils.ecdiff
  (:require 
            [ui.render.engine.surface.targets :as tui]))

(defn diff-val [a b]
  (cond
    (= a b) [nil nil a]
    (and (map? a) (map? b))
    (let [ks (distinct (concat (keys a) (keys b)))]
      (reduce
        (fn [[la lb cb] k]
          (let [ha (contains? a k)
                hb (contains? b k)]
            (cond
              (and ha (not hb)) [(assoc (or la {}) k (get a k)) lb cb]
              (and hb (not ha)) [la (assoc (or lb {}) k (get b k)) cb]
              :else (let [[da db dc] (diff-val (get a k) (get b k))]
                      [(if (some? da) (assoc (or la {}) k da) la)
                       (if (some? db) (assoc (or lb {}) k db) lb)
                       (if (some? dc) (assoc (or cb {}) k dc) cb)]))))
        [nil nil nil]
        ks))
    :else [a b nil]))

(defn diff-edn-strings [a-str b-str]
  (let [a (read-string a-str)
        b (read-string b-str)
        [only-a only-b both] (diff-val a b)]
    {:only-left only-a
     :only-right only-b
     :common both
     :equal? (and (nil? only-a) (nil? only-b))}))

(defn diff-view [res]
  (if (:equal? res)
    [:div {:look [:stack]}
     [:span {:look {:type :heading :tone :success}} "✓ Structurally identical"]]
    [:div {:look [:stack :gap :tight]}
     [:row {:look [:row :gap :tight]}
      [:span {:look {:type :heading :tone :danger}} "- only left: "]
      [:span {:look {:type :mono}} (pr-str (:only-left res))]]
     [:row {:look [:row :gap :tight]}
      [:span {:look {:type :heading :tone :success}} "+ only right:"]
      [:span {:look {:type :mono}} (pr-str (:only-right res))]]
     [:row {:look [:row :gap :tight]}
      [:span {:look {:ink :muted}} "= common:    "]
      [:span {:look {:type :mono :ink :muted}} (pr-str (:common res))]]]))

(defn main []
  (let [argv (ec.sys/argv)
        fa (first argv)
        fb (second argv)]
    (if (or (nil? fa) (nil? fb))
      (println "usage: ecdiff <a.edn|inline-a> <b.edn|inline-b>")
      (let [sa (if (ec.io.files/exists? fa) (ec.io.files/read fa) fa)
            sb (if (ec.io.files/exists? fb) (ec.io.files/read fb) fb)
            res (diff-edn-strings sa sb)]
        (tui/print-tui! (diff-view res) {:palette :workstation})))))
