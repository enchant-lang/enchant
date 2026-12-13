;; test/ec/code/editor_test.ec — the modal editor, driven by keys.
;;
;; Each case starts from a source, presses keys as a person would, and checks
;; the text, the selection and the mode. Structure must survive every step.
(ns editor-test
  (:require [clojure.string :as str]
            [ec.dev.source.syntax :as sx]
            [enchant.editor :as ed]
            [ec.dev.source.history :as hist]))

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
(defn fresh [src] (ed/init src nil))
(defn balanced? [st] (sx/balanced? (sx/read-tree (:src st))))

(println "== moving")
(let [st (fresh "(defn f [x]\n  (+ x 1))\n\n(def y 2)")]
  (check! "starts on the first form" (= "(defn f [x]\n  (+ x 1))" (sel-text st)))
  (check! "j goes in" (= "defn" (sel-text (press st "j"))))
  (check! "l goes to the next form" (= "f" (sel-text (press st "j" "l"))))
  (check! "counts repeat" (= "(+ x 1)" (sel-text (press st "j" "3" "l"))))
  (check! "k goes out" (= "(defn f [x]\n  (+ x 1))" (sel-text (press st "j" "l" "k"))))
  (check! "w walks in reading order" (= ["defn" "f" "[x]" "x"] (mapv (fn [n] (sel-text (apply press st (repeat n "w")))) [1 2 3 4])))
  (check! "] steps definitions" (= "(def y 2)" (sel-text (press st "]"))))
  (check! "alt-i / alt-o (Helix tree keys)" (= "defn" (sel-text (press st "alt-i"))))
  (check! "arrows walk the tree too" (= "f" (sel-text (press st "down" "right")))))

(println "== typing keeps structure")
(let [st (fresh "(f a)")]
  (let [s1 (-> st (press "j" "l" "a") (typed " (g b"))]
    (check! "an opener types its pair" (= "(f a (g b))" (:src s1)) (:src s1))
    (check! "insert mode" (= :insert (:mode s1)))
    (let [s2 (typed s1 ")")]
      (check! "a closer steps over the existing one" (= "(f a (g b))" (:src s2)) (:src s2))
      (let [s3 (press s2 "esc")]
        (check! "esc selects the form just typed" (= "(g b)" (sel-text s3)) (sel-text s3))
        (check! "back to normal" (= :normal (:mode s3))))))
  (let [s (-> st (press "j" "l" "a") (typed " \"hi") (press "esc"))]
    (check! "quotes pair" (= "(f a \"hi\")" (:src s)) (:src s)))
  (let [s (-> st (press "A") (typed " ()") (press "backspace" "backspace"))]
    (check! "backspace on an empty pair removes both" (= "(f a )" (:src s)) (:src s)))
  (let [s (-> st (press "A") (press "backspace" "backspace" "backspace"))]
    (check! "backspace never unbalances" (balanced? s) (:src s)))
  (let [s (-> (fresh "(let [x 1]\n  x)") (press "j" "l" "l" "a") (press "enter") (typed "y") (press "esc"))]
    (check! "enter indents the new line" (= "(let [x 1]\n  x\n  y)" (:src s)) (:src s))))

(println "== editing")
(let [st (fresh "(f (g x) y)")]
  (check! "d deletes and yanks" (= "(f y)" (:src (press st "j" "l" "d"))))
  (check! "p pastes the yanked form" (= "(f y (g x))" (:src (press st "j" "l" "d" "p"))) (:src (press st "j" "l" "d" "p")))
  (check! "r raises" (= "(g x)" (:src (press st "j" "l" "r"))))
  (check! "> slurps" (= "(f (g x y))" (:src (press st "j" "l" ">"))))
  (check! "< barfs" (= "(f (g) x y)" (:src (press st "j" "l" "<"))))
  (check! "m s [ wraps" (= "(f [(g x)] y)" (:src (press st "j" "l" "m" "s" "["))))
  (check! "m d removes delimiters" (= "(f g x y)" (:src (press st "j" "l" "m" "d"))))
  (check! "m r [ changes delimiters" (= "(f [g x] y)" (:src (press st "j" "l" "m" "r" "["))))
  (check! "J moves later" (= "(f y (g x))" (:src (press st "j" "l" "J"))))
  (check! "# discards" (= "(f #_(g x) y)" (:src (press st "j" "l" "#"))))
  (let [s (-> st (press "j" "l" "W") (typed "h") (press "esc"))]
    (check! "W wraps in a call and types its head" (= "(f (h (g x)) y)" (:src s)) (:src s)))
  (let [s (-> (fresh "(f (g (h x)))") (press "T"))]
    (check! "T threads" (str/starts-with? (:src s) "(-> x") (:src s))
    (check! "T again unthreads" (= "(f (g (h x)))" (:src (press s "T"))) (:src (press s "T")))))

(println "== many places at once")
(let [st (fresh "(defn area [r] (* r r))")
      s (-> st (press "j" "l" "l" "j" "*"))]
  (check! "* selects every use" (= 2 (count (:extra s))) (:extra s))
  (let [s2 (-> s (press "c") (typed "radius") (press "esc"))]
    (check! "c changes them all" (= "(defn area [radius] (* radius radius))" (:src s2)) (:src s2))
    (check! "one undo takes it all back" (= (:src st) (:src (press s2 "u"))) (:src (press s2 "u")))))

(println "== history")
(let [st (fresh "(a b c)")
      s (press st "j" "d" "d")]
  (check! "two deletes" (= "(c)" (:src s)) (:src s))
  (check! "u undoes one" (= "(b c)" (:src (press s "u"))))
  (check! "u u undoes both" (= "(a b c)" (:src (press s "u" "u"))))
  (check! "U redoes" (= "(b c)" (:src (press s "u" "u" "U"))))
  (check! "undo is itself recorded" (= 4 (count (:records (:hist (press s "u" "u"))))))
  (let [h (press s "space" "h")]
    (check! "space h opens history at now" (and (= :history (:mode h)) (= 2 (:scrub h))))
    (let [back (press h "k" "k" "enter")]
      (check! "restoring the start is a new edit" (and (= "(a b c)" (:src back)) (= 3 (count (filter (fn [r] (= :edit (:kind r))) (:records (:hist back))))))
              (:src back)))))

(println "== finding")
(let [st (fresh "(defn area [r] (* r r))\n(defn ring [r] (- (area r) 1))")]
  (let [s (-> st (press "/") (typed "area") (press "enter"))]
    (check! "search selects a match" (= "area" (sel-text s)) (sel-text s))
    (check! "n goes to the next" (= [43 47] (:sel (press s "n"))) (:sel (press s "n"))))
  (let [s (-> st (press "]" "j" "l" "l" "l" "j" "l" "j") (press "g" "d"))]
    (check! "g d goes to the definition" (str/starts-with? (sel-text s) "(defn area") (sel-text s))
    (check! "ctrl-o comes back" (= "area" (sel-text (press s "ctrl-o"))) (sel-text (press s "ctrl-o")))))

(println "== discoverability")
(let [st (fresh "(f x)")]
  (check! "a prefix waits and lists what follows" (and (= ["m"] (:pending (press st "m")))
                                                      (some (fn [[k _]] (= "s" k)) (ed/continuations ["m"]))))
  (check! "an unknown key explains itself" (str/includes? (get-in (press st "Z") [:msg :text]) "Nothing on"))
  (check! "the palette finds commands by words" (= :struct/slurp (:id (first (ed/palette-hits "pull next")))))
  (check! "the palette runs what it finds" (= "(f x)" (:src (-> st (press "space" "space") (typed "slurp") (press "enter"))))))

(println "== running code")
(let [st (fresh "(ns scratch-eval)\n(defn sq [x] (* x x))\n(sq 7)")
      s (press st "E")]
  (check! "E loads the file" (get-in s [:eval :ok]) (:eval s))
  (let [s2 (press s "]" "]" "e")]
    (check! "e evaluates the form" (= "49" (get-in s2 [:eval :text])) (:eval s2))))

(println "== typing freely, paired on the way out")
(let [st (fresh "(defn f [x]\n  (+ x 1))")
      s1 (press st "j" "l" "l" "l" "A" "]" "x")]
  (check! "a closer with nothing to close is typed" (str/includes? (:src s1) "1]x)") (:src s1))
  (let [s2 (press s1 "esc")]
    (check! "Esc offers the fixes" (= :balance (:mode s2)) (:mode s2))
    (check! "the problem is named" (str/includes? (get-in s2 [:balance :problem :what]) "closes nothing"))
    (let [s3 (press s2 "1")]
      (check! "choosing a fix pairs and leaves insert" (and (= :normal (:mode s3)) (balanced? s3)) [(:mode s3) (:src s3)])
      (check! "the edit is named by its shape" (= "Change 1 → 1x in f" (:label (peek (:records (:hist s3))))) (:label (peek (:records (:hist s3)))))))
  (let [s4 (press s1 "esc" "esc")]
    (check! "Esc again keeps typing" (= :insert (:mode s4))))
  (let [s5 (press s1 "esc" "!")]
    (check! "! leaves it unpaired" (and (= :normal (:mode s5)) (not (balanced? s5))))))

(let [st (fresh "(f (+ x 1) y)")
      ;; delete the `)` after 1 and type one after y: a slurp, typed by hand
      s1 (press st "j" "l" "A" "backspace")]
  (let [s2 (press (assoc s1 :carets [(dec (count (:src s1)))]) ")" "esc")]
    (check! "a sure fix is taken without asking" (= :normal (:mode s2)) [(:mode s2) (:src s2)])))

(println "== typed edits found as operations")
(let [st (fresh "(f (+ x 1) y)")
      ;; type the slurp by hand: remove the `)` after 1, add one after y
      s1 (assoc st :mode :insert :carets [10] :insert {:before (:src st) :steps [] :sel-before (:sel st) :label "Insert"})
      s1 (-> s1 (assoc :src "(f (+ x 1 y))") (assoc-in [:insert :steps] [[[9 10 ""] [12 12 ")"]]]) (assoc-in [:insert :typed?] true) (assoc :carets [12]))
      s2 (press s1 "esc")]
  (check! "a hand-typed slurp is recorded as one" (= "Pull in next form" (:label (peek (:records (:hist s2))))) (:label (peek (:records (:hist s2)))))
  (check! "and keeps its keystrokes' name" (= "Insert" (:typed (peek (:records (:hist s2)))))))

(println "== save offers to pair")
(let [st (assoc (fresh "(def a (f 1)") :path nil)
      s1 (press st "ctrl-s")]
  (check! "save asks first" (= :balance (:mode s1)) (:mode s1))
  (let [s2 (press s1 "1")]
    (check! "the fix is an edit of its own" (and (balanced? s2) (= :balance (:op (peek (:records (:hist s2))))))
            [(:src s2) (:op (peek (:records (:hist s2))))])))

(println "== the mouse")
(let [st (fresh "(defn f [x]\n  (+ x 1))\n\n(def y 2)")
      s1 (ed/handle-event st [:ed/hover {:row 1 :col 3}])]
  (check! "hover finds the form under the mouse" (= "+" (subs (:src s1) (get-in s1 [:hover :p]) (inc (get-in s1 [:hover :p])))))
  (check! "hover off the code clears it" (nil? (:hover (ed/handle-event s1 [:ed/hover {:row -1 :col -1}]))))
  (let [s2 (ed/handle-event st [:ed/click {:row 1 :col 5}])
        s3 (ed/handle-event s2 [:ed/click {:row 1 :col 5}])]
    (check! "click selects the form" (= "x" (sel-text s2)) (sel-text s2))
    (check! "click again widens it" (= "(+ x 1)" (sel-text s3)) (sel-text s3)))
  (check! "a clicked command runs" (= "f" (sel-text (ed/handle-event (press st "j") [:ed/run :nav/next]))))
  (check! "the wheel scrolls" (= 2 (:top (ed/handle-event (fresh (str/join "\n" (map (fn [i] (str "(def a" i " " i ")")) (range 12)))) [:ed/scroll {:dy 2}]))))
  (let [m (ed/handle-event st [:ed/menu {:row 1 :col 5}])]
    (check! "right-click selects and opens a menu" (and (= "x" (sel-text m)) (= {:row 1 :col 5} (:menu m))) [(sel-text m) (:menu m)])
    (check! "hover leaves the menu open" (some? (:menu (ed/handle-event m [:ed/hover {:row 0 :col 0}]))))
    (check! "anything else closes it" (nil? (:menu (ed/handle-event m [:ed/key (key-ev "j")])))))
  (let [d (ed/handle-event st [:ed/double {:row 1 :col 7}])]
    (check! "double-click starts typing there" (and (= :insert (:mode d)) (= [19] (:carets d))) [(:mode d) (:carets d)]))
  (check! "a breadcrumb selects its form" (= "(+ x 1)" (sel-text (ed/handle-event st [:ed/select [14 21]])))
          (sel-text (ed/handle-event st [:ed/select [14 21]])))
  (let [s4 (-> st (press "j") (press "d"))
        h (ed/handle-event s4 [:ed/scrub 0])]
    (check! "a history row shows that version" (and (= :history (:mode h)) (= 0 (:scrub h))) [(:mode h) (:scrub h)])
    (check! "restoring it brings the file back" (= (:src st) (:src (ed/handle-event h [:ed/restore])))
            (:src (ed/handle-event h [:ed/restore])))))

(println (str "editor: " @pass " passed, " @fail " failed"))
(when (pos? @fail) (ec.sys/exit 1))
