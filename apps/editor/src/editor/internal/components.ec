;; editor.internal.components — the small parts Enchant Edit's screen is made of.
;;
;; Each part is a function from plain data to a portable tree, so the
;; terminal, the GPU window and the Web draw the same thing, each as well as
;; it can: the Web gets keycaps, pills and inline code; the terminal gets the
;; same words in cells. Parts take an optional options map as their last
;; argument (a second arity), so the common call stays short.
;;
;;   chip      a key, as a keycap                 (chip "m d")
;;   tag       a short word for what a thing is   (tag "Function")
;;   caption   a section's name                   (caption "Actions")
;;   prose     a sentence, `code` set as code     (prose "`ns` names …")
;;   code      a piece of code                    (code "(rate-for day)")
;;   action    a command you can press or click   (action cmd)
;;   choice    one of several numbered options    (choice 0 "Close it …")
;;   nav-item  a place to go, in a list           (nav-item {:name "price" …})
;;   button    a toolbar button                   (button "Save" [:ed/run :file/save])
(ns ^:native editor.internal.components
  (:require [clojure.string :as str]))

(defonce target
  ;; The target the screen is being drawn for: :tui, :gui or :web.
  (atom :tui))

(defn web? [] (= :web @target))

;; ── layout ──────────────────────────────────────────────────────────────

(defn tx [opts & body] (into [:span opts] body))
(defn row [opts & kids] (into [:row (merge {:gap 0} opts)] (remove nil? kids)))
(defn col
  "A column. Bare spans become rows: a column of inline spans would otherwise
   flow together as one paragraph."
  [opts & kids]
  (into [:stack (merge {:gap 0} opts)]
        (map (fn [k] (if (and (vector? k) (= :span (first k))) [:row {} k] k)) (remove nil? kids))))
(defn spacer [] [:row {:grow 1} ""])

(defn glyph
  "A symbol the target's font can draw (the GPU font is ASCII only)."
  [k]
  (if (= :gui @target)
    (get {:brand ">" :dot "*" :ell "..." :sep ">" :tip "*" :more ">" :here ">" :fn "f" :val "=" :macro "m"
          :ns "#" :note ";" :other "-" :warn "!"} k "?")
    (get {:brand "◆" :dot "●" :ell "…" :sep "›" :tip "✦" :more "›" :here "▸" :fn "ƒ" :val "=" :macro "μ"
          :ns "◇" :note "※" :other "·" :warn "▲"} k "?")))

(defn clip [s n] (let [s (str s) e (glyph :ell)] (if (> (count s) n) (str (subs s 0 (max 0 (- n (count e)))) e) s)))

;; ── words ───────────────────────────────────────────────────────────────

(defn key-label [k]
  (-> k (str/replace "space" "␣") (str/replace "alt-" "⌥") (str/replace "ctrl-" "^")
      (str/replace "right" "→") (str/replace "left" "←") (str/replace "up" "↑") (str/replace "down" "↓")
      (str/replace "esc" "Esc") (str/replace "enter" "↵")))

(defn chip
  "A key as a keycap; a sequence (\"m d\") as one cap per key. On the
   terminal `w` pads it so labels after keys line up."
  ([k] (chip k nil))
  ([k w]
   (let [parts (str/split (str k) #" ")]
     (if (web?)
       (if (= 1 (count parts))
         [:span {:chip true :paint [:neutral :soft]} (key-label k)]
         (into [:row {:gap 3}] (map (fn [p] [:span {:chip true :paint [:neutral :soft]} (key-label p)]) parts)))
       (let [l (key-label k)]
         (tx {:paint [:neutral :soft]} (str " " l (apply str (repeat (max 0 (- (or w 0) (count l) 1)) " ")))))))))

(defn tag
  "A short word for what something is, as a pill."
  ([label] (tag label :accent))
  ([label tone]
   (if (web?)
     [:span {:pill true :paint [tone :soft]} (str/upper-case (str label))]
     (tx {:paint [tone :soft]} (str " " (str/upper-case (str label)) " ")))))

(defn caption
  "A section's name."
  [s]
  (if (web?) (tx {:ink :text-3 :type :caption} (str/upper-case s)) (tx {:ink :text-3 :fade true} (str/upper-case s))))

(defn code
  "A piece of code, in the code face."
  ([s] (code s {}))
  ([s opts] (tx (merge {:ink :text :type :mono} opts) (str s))))

(defn prose
  "A sentence. Text between backticks is code: set in the code face on the
   Web, plain on the terminal (where everything is code-faced)."
  ([s] (prose s {}))
  ([s opts]
   (let [s (str s) ink (get opts :ink :text-2)]
     (if (web?)
       (let [segs (str/split s #"`")]
         [:stack {}
          (into [:span (merge {:ink ink} (dissoc opts :ink))]
                (map-indexed (fn [i seg] (if (odd? i) [:span {:ink :text :type :mono :inline-code true} seg] seg)) segs))])
       [:stack {} [:span (merge {:ink ink} (dissoc opts :ink)) (str/replace s "`" "")]]))))

;; ── things to press ─────────────────────────────────────────────────────

(defn action
  "A command, pressable: what it does on the left, its key on the right.
   `cmd` is an editor command ({:id :keys :label :doc}). Clicking runs it."
  ([cmd] (action cmd {}))
  ([cmd {:keys [label w event]}]
   (let [w (or w 40) k (first (:keys cmd))]
     (row {:gap 8 :pad (if (web?) [3 6] 0) :align :center :rounded true
           :on-click (or event [:ed/run (:id cmd)]) :title (:doc cmd)
           :key (keyword (str "act-" (namespace (:id cmd)) "-" (name (:id cmd))))}
       (tx {:ink :text} (clip (or label (:label cmd)) (- w 8)))
       (spacer)
       (chip k 4)))))

(defn choice
  "Option `i` of a numbered choice: its number as a key, then what it does.
   The first option is the one recommended."
  ([i label] (choice i label {}))
  ([i label {:keys [w event best? hint]}]
   (let [w (or w 40)]
     (row {:gap 10 :pad (if (web?) [4 6] 0) :align :center :rounded true
           :surface (when best? :selected)
           :on-click (or event [:ed/choose i]) :key (keyword (str "choice-" i))}
       (chip (str (inc i)))
       (col {}
         (prose label {:ink (if best? :text :text-2)})
         (when hint (tx {:ink :text-3 :type :small} hint)))))))

(defn nav-item
  "A place to go, in a list: a glyph saying what it is, its name, a detail.
   {:glyph :tone :name :detail :here? :mark :event :key :title :w}"
  [{:keys [glyph-k tone nm detail here? mark event key title w]}]
  (let [w (or w 24)]
    (row {:gap 8 :pad (if (web?) [3 8] [0 0]) :rounded true :align :center
          :surface (when here? :selected) :on-click event :key key :title title}
      (tx {:ink (or tone :text-3) :type :mono} (glyph glyph-k))
      (tx {:ink (if here? :accent :text) :type (when here? :heading) :nowrap true}
          (clip nm (max 6 (- w 4 (if (and detail (web?)) (min 10 (count detail)) 0)))))
      (when (and detail (web?)) (tx {:ink :text-3 :type :mono :nowrap true} (clip detail (max 4 (- w (count nm) 6)))))
      (spacer)
      (when mark (tx {:ink (second mark)} (first mark))))))

(defn button
  "A toolbar button: an optional glyph and a label; the hint (its keys) shows
   on hover. `:active?` marks the panel it opened; `:off?` dims it;
   `:compact?` keeps only the glyph (narrow screens)."
  ([label event] (button label event {}))
  ([label event {:keys [glyph hint tone active? off? compact?]}]
   (row {:gap 5 :pad (if (web?) [2 8] 0) :rounded true :align :center
         :on-click event :title hint :key (keyword (str "btn-" (str/lower-case (str/replace (str label) #"[^A-Za-z0-9]+" "-"))))
         :surface (when active? :selected)
         :paint (when (and (= tone :accent) (not off?)) [:accent :soft])}
     (when glyph (tx {:ink (if off? :text-3 :text-2)} glyph))
     (when-not (and compact? glyph)
       (tx {:ink (cond off? :text-3 (= tone :accent) :accent :else :text-2) :type :small :nowrap true} label)))))
