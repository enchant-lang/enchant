(ns profile (:require [lab :as lab] [enchant.notebook :as f] [ui.render.web :as web] [ui.render.session :as live]
                      [ui.render.engine.diff :as diff] [ui.patterns :as motif] [ui.catalog.audit :as oracle]))
(defn now [] (ec.lang.time/mono :microsecond))
(def session (live/create-session (lab/spec)))
(defn sample [before event]
  (let [start (now) _ (live/dispatch! session event) a (now)
        tree (live/render-hiccup session :web) b (now)
        html (:tree (web/compile-tree tree)) c (now)
        ops (diff/wire-ops (diff/diff before html) ec.html/render)
        json (ec.data.codec.json/encode ops) d (now)]
    (println (pr-str [(name (first event)) (- a start) (- b a) (- c b) (- d c)
                      (count json) (count (get @(:history session) :stack))]))
    html))
(let [initial (live/render-hiccup session :web)]
  (println "event dispatch_us view_us compile_us diff_encode_us wire_chars history_depth")
  (reduce sample (:tree (web/compile-tree initial))
    (concat [[:ed/run :nav/in] [:ed/run :nav/next] [:ed/run :nav/next] [:ed/run :nav/next]]
            (mapcat (fn [_] [[:ed/run :nav/prev] [:ed/run :nav/next]]) (range 8))
            [[:ed/run :struct/thread] [:ed/run :hist/undo] [:page :book] [:lens :impact] [:page :editor]])))

;; Run structural checks separately from the timed path.
(doseq [page [:editor :book :review]]
  (let [tree (lab/screen (assoc (lab/fresh) :page page :ui/target :web))
        compiled (:tree (web/compile-tree tree))
        audit (oracle/audit-hiccup compiled)]
    (println page (count (motif/nesting tree))
             (pr-str (select-keys audit [:score :smells_hit :no_leaks :a11y :semantic :max_div_depth])))))

(let [source (apply str (map (fn [i] (str "* Test " i "\n#+begin_src enchant :id test" i
                                         "\n(defn f" i " [x] (+ x 2))\n#+end_src\n")) (range 80)))
      before (f/document source)
      changed (str "One paragraph\n" source)
      start (now) cold (f/document changed) mid (now) warm (f/refresh before changed) end (now)]
  (println "80 cells, one prose insertion, cold / incremental (us)" (- mid start) (- end mid) (= cold warm)))
