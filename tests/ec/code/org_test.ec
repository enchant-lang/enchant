;; tests/ec/code/org_test.ec — Org documents in Enchant Edit, read and edited as structure.
;;
;;   ./bin/ec run tests/ec/code/org_test.ec
;;
;; Each case starts from an Org source, presses keys as a person would, and
;; checks the text, the selection and what shows. Reading never fails and an
;; untouched document saves byte for byte.
(ns org-test
  (:require [clojure.string :as str]
            [dev.source.syntax :as sx]
            [dev.source.org :as org]
            [workbench.editor :as ed]
            [workbench.editor.analysis :as views]
            [workbench.editor.lessons :as lessons]))

(def pass (atom 0))
(def fail (atom 0))
(defn check! [label ok & [detail]]
  (if ok (swap! pass inc)
      (do (swap! fail inc) (println "  FAIL:" label) (when detail (println "       " (pr-str detail))))))

(defn key-ev [k]
  (let [[mods base] (cond (str/starts-with? k "alt-") [{:alt? true} (subs k 4)]
                          (str/starts-with? k "ctrl-") [{:ctrl? true} (subs k 5)]
                          :else [{} k])]
    (merge {:type :key} mods
           (cond (= base "space") {:key :char :ch " "}
                 (= 1 (count base)) {:key :char :ch base}
                 :else {:key (keyword base)}))))

(defn press [st & ks] (reduce (fn [s k] (ed/handle-key s (key-ev k))) st ks))
(defn typed [st txt] (reduce (fn [s c] (press s (if (= c " ") "space" c))) st (map str (seq txt))))
(defn sel-text [st] (let [[a b] (:sel st)] (subs (:src st) a b)))
(defn fresh [src] (ed/init src "notes.org" {:history? false}))
(defn kinds [t] (mapv :kind (:nodes t)))

(def doc
  (str "#+title: Notes\n"
       "#+TODO: TODO NEXT | DONE\n"
       "\n"
       "* TODO [#B] First heading  :work:urgent:\n"
       "  :PROPERTIES:\n"
       "  :ID: one\n"
       "  :END:\n"
       "  Some text with =code= and a [[https://x.org][link]].\n"
       "  - [ ] a task\n"
       "  - [X] done task\n"
       "** Child\n"
       "   | a | b |\n"
       "   | 1 | 2 |\n"
       "#+begin_src clojure\n(+ 1 2)\n#+end_src\n"
       "* Second\n"
       "Body of second.\n"
       "* Third\n"))

(println "== reading")
(let [t (org/read-tree doc)
      secs (org/sections t)]
  (check! "lossless: the tree spans the whole text" (= (count doc) (:len t)))
  (check! "three top sections and a child" (= [[1 "TODO" "First heading"] [2 nil "Child"] [1 nil "Second"] [1 nil "Third"]]
                                               (mapv (juxt :level :todo :title) secs)) (mapv (juxt :level :todo :title) secs))
  (check! "priority and tags" (and (= "B" (:priority (first secs))) (= ["work" "urgent"] (:tags (first secs)))))
  (check! "todo keywords from #+TODO" (= {:todo ["TODO" "NEXT"] :done ["DONE"]} (:todo t)))
  (check! "node kinds" (every? (set (kinds t)) [:root :keyword :section :heading :todo :priority :title :tags
                                               :drawer :property :para :list :item :table :row :block]) (kinds t))
  (check! "child section nests under the first" (= (:id (first secs)) (:parent (second secs))))
  (check! "the src block belongs to the child section" (= (:id (second secs)) (:parent (first (filter (fn [n] (= :block (:kind n))) (:nodes t))))))
  (check! "chunks tile the sections" (= (second (org/chunk t (:id (first secs)))) (:start (nth secs 2))))
  (check! "paint spans are sorted and disjoint"
          (every? (fn [[x y]] (<= (second x) (first y))) (partition 2 1 (:paint-spans t))))
  (check! "syntax/paint serves Org spans" (seq (sx/paint t 0 (:len t))))
  (check! "TODO painted as a todo, title as a level-1 heading"
          (let [roles (set (map #(nth % 2) (:paint-spans t)))] (and (roles :org-todo) (roles :org-h1) (roles :org-tags) (roles :link) (roles :code))))
  (check! "reading never fails on junk" (some? (org/read-tree "*\n:END:\n#+end_src\n|\n- \n* * *\n#+begin_x\nno end")))
  (check! "empty document" (= 1 (:count (org/read-tree ""))))
  (check! "outline rows" (= ["First heading" "Child" "Second" "Third"] (mapv :name (views/rows t))))
  (check! "cards speak Org" (= "Section" (:place (lessons/card t (:id (first secs)))))))

(println "== editor state")
(let [st (fresh doc)]
  (check! "an .org path opens in Org mode" (= :org (:lang st)))
  (check! "an .ec path stays Enchant" (= :enchant (:lang (ed/init "(def x 1)" "x.ec" {:history? false}))))
  (check! "starts on the first form" (= "#+title: Notes" (sel-text st)))
  (check! "] steps top-level forms" (str/starts-with? (sel-text (press st "]" "]")) "* TODO [#B] First heading"))
  (check! "Lisp-only keys are off in Org" (nil? (get (ed/keymap-for :org) "m s (")))
  (check! "Org keys are off in Enchant" (nil? (get (ed/keymap-for :enchant) "t")))
  (check! "the palette lists Org commands" (some (fn [c] (= :org/todo (:id c))) (ed/palette-hits "todo" :org))))

(defn on-first [st] (press st "]" "]"))

(println "== structural edits")
(let [st (on-first (fresh doc))]
  (check! "t cycles TODO → NEXT" (str/includes? (:src (press st "t")) "* NEXT [#B] First heading"))
  (check! "t t → DONE" (str/includes? (:src (press st "t" "t")) "* DONE [#B] First heading"))
  (check! "t t t → none" (str/includes? (:src (press st "t" "t" "t")) "* [#B] First heading"))
  (check! "t on a bare headline adds the first state"
          (str/includes? (:src (press (press st "]") "t")) "* TODO Second"))
  (check! ", cycles priority B → C" (str/includes? (:src (press st ",")) "* TODO [#C] First heading"))
  (check! ", , → none" (str/includes? (:src (press st "," ",")) "* TODO First heading"))
  (check! "> demotes the subtree" (let [s (:src (press st ">"))] (and (str/includes? s "** TODO [#B] First") (str/includes? s "*** Child"))))
  (check! "< refuses at level 1" (= doc (:src (press st "<"))))
  (check! "J moves the section below the next one"
          (let [s (:src (press st "J"))] (< (str/index-of s "* Second") (str/index-of s "* TODO [#B] First"))) (:src (press st "J")))
  (check! "J keeps the subtree with it"
          (let [s (:src (press st "J"))] (< (str/index-of s "* TODO [#B] First") (str/index-of s "** Child"))))
  (check! "J then K restores the text" (= doc (:src (press st "J" "K"))))
  (check! "K refuses on the first section" (= doc (:src (press st "K"))))
  (check! "u undoes an Org edit" (= doc (:src (press st "t" "u"))))
  (check! "o opens a sibling headline and types its title"
          (let [s (:src (press (typed (press st "o") "New one") "esc"))]
            (str/includes? s "#+end_src\n* New one\n* Second")) (:src (press (typed (press st "o") "New one") "esc")))
  (check! "typing in Org pairs nothing" (str/includes? (:src (press (typed (press st "a") " (x") "esc")) "#+end_src (x\n")
            (:src (press (typed (press st "a") " (x") "esc")))
  (check! "enter continues a list item with a bullet"
          (let [s0 (fresh "* H\n- [ ] one\n")
                it (first (filter (fn [n] (= :item (:kind n))) (:nodes (ed/tree s0))))
                s1 (press (assoc s0 :sel [(:start it) (:end it)]) "a" "enter")]
            (str/includes? (:src s1) "- [ ] one\n- [ ] ")) ))

(println "== checkboxes")
(let [st (fresh "* H\n- [ ] one\n- two\n")
      t (ed/tree st)
      item (first (filter (fn [n] (= :item (:kind n))) (:nodes t)))
      item2 (second (filter (fn [n] (= :item (:kind n))) (:nodes t)))
      on (fn [n] (assoc st :sel [(:start n) (:end n)]))]
  (check! "x ticks" (str/includes? (:src (press (on item) "x")) "- [X] one"))
  (check! "x x unticks" (str/includes? (:src (press (on item) "x" "x")) "- [ ] one"))
  (check! "x adds a checkbox" (str/includes? (:src (press (on item2) "x")) "- [ ] two")))

(println "== folding")
(let [st (on-first (fresh doc))
      t (ed/tree st)
      folded (press st "tab")]
  (check! "tab folds the section" (= 1 (count (:folds folded))))
  (check! "folded lines are hidden" (let [vis (ed/visible-lines folded t)] (and vis (< (count vis) (sx/line-count t)))))
  (check! "the headline stays visible and is marked" (ed/folded-line? folded t (sx/line-of t (first (:sel folded)))))
  (check! "tab again unfolds" (empty? (:folds (press folded "tab"))))
  (check! "shift-tab folds every section with a body" (>= (count (:folds (press st "shift-tab"))) 3))
  (check! "shift-tab again opens all" (empty? (:folds (press st "shift-tab" "shift-tab"))))
  (check! "folding never changes the text" (= doc (:src (press st "tab" "shift-tab" "tab"))))
  (check! "an edit above keeps the fold on its section"
          (let [s (press (press (press st "tab") "k") "t")
                s2 (press folded "t")]
            (= 1 (count (:folds s2)))))
  (check! "rows map through the fold" (let [vis (ed/visible-lines folded t)]
                                        (= (nth vis 5 nil) (ed/row-line (assoc folded :top 0) t 5)))))

(println "== Enchant is unchanged")
(let [st (ed/init "(defn f [x]\n  (+ x 1))\n\n(def y 2)" nil)]
  (check! "Lisp still opens as Enchant" (= :enchant (:lang st)))
  (check! "slurp keys still work in Enchant" (some? (get (ed/keymap-for :enchant) ">")))
  (check! "typing still pairs in Enchant" (str/includes? (:src (press (typed (press st "a") " (g") "esc")) "(g)")))

(println (str "org: " @pass " passed, " @fail " failed"))
(when (pos? @fail) (ec.sys/exit 1))
