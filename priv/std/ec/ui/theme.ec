;; Enchant Portable UI — Loom Perceptual Design Systems (`ec.ui.theme`).
;;
;; Single source of truth for colors, surface ladders, inks, lines, and
;; `[tone weight]` paints across GPU GUI (ARGB u32), TUI (24-bit ANSI RGB),
;; and Web (CSS custom properties). Mirrors `loom.paint` & `loom.systems`.
(ns ec.ui.theme
  (:require [clojure.string :as str]))

(def systems
  {:loom
   {:id :loom
    :name "Loom"
    :mode :dark
    :surfaces {:frame    [16 19 25]
               :base     [20 23 29]
               :sunken   [14 17 22]
               :inset    [24 28 36]
               :surface  [30 35 44]
               :card     [30 35 44]
               :subtle   [25 29 37]
               :raised   [38 44 55]
               :overlay  [44 51 64]
               :field    [17 20 27]
               :hover    [42 49 62]
               :selected [47 58 84]
               :plain    nil}
    :inks {:text    [236 240 246]
           :text-2  [168 176 190]
           :text-3  [114 122 138]
           :muted   [146 154 170]
           :accent  [136 168 255]
           :success [92 214 134]
           :warning [242 190 78]
           :danger  [248 118 118]
           :info    [110 198 255]}
    :lines {:subtle [46 53 66]
            :normal [64 74 92]
            :strong [96 110 136]
            :focus  [124 158 255]}
    :paints {:neutral {:solid {:bg [74 84 102]  :fg [242 245 250] :border [96 108 130]}
                       :soft  {:bg [36 42 54]   :fg [214 220 232] :border [58 67 84]}
                       :plain {:bg nil          :fg [208 214 226] :border nil}}
             :accent  {:solid {:bg [98 114 238] :fg [255 255 255] :border [132 146 255]}
                       :soft  {:bg [40 46 82]   :fg [182 196 255] :border [76 88 156]}
                       :plain {:bg nil          :fg [146 172 255] :border nil}}
             :success {:solid {:bg [38 138 78]  :fg [255 255 255] :border [66 176 108]}
                       :soft  {:bg [26 56 40]   :fg [126 232 162] :border [48 106 72]}
                       :plain {:bg nil          :fg [102 220 144] :border nil}}
             :warning {:solid {:bg [184 128 24] :fg [20 18 14]    :border [222 166 54]}
                       :soft  {:bg [62 48 22]   :fg [248 206 108] :border [124 94 40]}
                       :plain {:bg nil          :fg [242 194 86]  :border nil}}
             :danger  {:solid {:bg [196 62 62]  :fg [255 255 255] :border [230 92 92]}
                       :soft  {:bg [68 30 34]   :fg [255 154 154] :border [136 58 64]}
                       :plain {:bg nil          :fg [248 124 124] :border nil}}
             :info    {:solid {:bg [42 122 196] :fg [255 255 255] :border [78 156 228]}
                       :soft  {:bg [26 48 74]   :fg [142 212 255] :border [54 96 144]}
                       :plain {:bg nil          :fg [116 200 255] :border nil}}}
    :radius {:none 0 :control 6 :surface 10 :editorial 14 :pill 999 :round 999}}

   :ledger
   {:id :ledger
    :name "Ledger"
    :mode :light
    :surfaces {:frame    [238 234 226]
               :base     [248 245 239]
               :sunken   [236 231 222]
               :inset    [242 238 230]
               :surface  [255 253 249]
               :card     [255 253 249]
               :subtle   [244 240 232]
               :raised   [255 255 252]
               :overlay  [255 255 255]
               :field    [255 254 250]
               :hover    [235 229 218]
               :selected [224 233 248]
               :plain    nil}
    :inks {:text    [28 25 22]
           :text-2  [84 78 70]
           :text-3  [128 120 110]
           :muted   [108 100 92]
           :accent  [176 68 32]
           :success [34 118 64]
           :warning [156 96 14]
           :danger  [184 36 44]
           :info    [38 96 168]}
    :lines {:subtle [222 216 205]
            :normal [186 178 164]
            :strong [96 90 82]
            :focus  [176 68 32]}
    :paints {:neutral {:solid {:bg [42 38 34]   :fg [250 247 242] :border [42 38 34]}
                       :soft  {:bg [236 231 222] :fg [42 38 34]   :border [196 188 176]}
                       :plain {:bg nil           :fg [64 58 52]   :border nil}}
             :accent  {:solid {:bg [176 68 32]  :fg [255 252 248] :border [144 52 22]}
                       :soft  {:bg [248 228 218] :fg [142 48 18]  :border [222 172 150]}
                       :plain {:bg nil           :fg [176 68 32]  :border nil}}
             :success {:solid {:bg [36 120 66]  :fg [255 255 255] :border [28 96 52]}
                       :soft  {:bg [222 244 228] :fg [26 92 48]   :border [166 212 180]}
                       :plain {:bg nil           :fg [34 118 64]  :border nil}}
             :warning {:solid {:bg [178 110 14] :fg [255 255 255] :border [144 86 10]}
                       :soft  {:bg [250 238 206] :fg [128 76 8]   :border [222 192 126]}
                       :plain {:bg nil           :fg [156 96 14]  :border nil}}
             :danger  {:solid {:bg [184 36 44]  :fg [255 255 255] :border [148 26 32]}
                       :soft  {:bg [252 224 226] :fg [148 24 32]  :border [226 168 172]}
                       :plain {:bg nil           :fg [184 36 44]  :border nil}}
             :info    {:solid {:bg [38 96 168]  :fg [255 255 255] :border [28 76 138]}
                       :soft  {:bg [224 236 250] :fg [28 74 138]  :border [168 198 232]}
                       :plain {:bg nil           :fg [38 96 168]  :border nil}}}
    :radius {:none 0 :control 2 :surface 2 :editorial 4 :pill 4 :round 999}}

   :reactor
   {:id :reactor
    :name "Reactor"
    :mode :dark
    :surfaces {:frame    [7 12 16]
               :base     [10 17 22]
               :sunken   [6 10 14]
               :inset    [13 22 29]
               :surface  [16 28 36]
               :card     [16 28 36]
               :subtle   [13 23 30]
               :raised   [22 38 48]
               :overlay  [26 44 56]
               :field    [8 14 19]
               :hover    [24 44 54]
               :selected [22 64 68]
               :plain    nil}
    :inks {:text    [224 248 240]
           :text-2  [136 188 180]
           :text-3  [86 128 126]
           :muted   [108 156 152]
           :accent  [72 248 164]
           :success [98 246 136]
           :warning [255 212 88]
           :danger  [255 102 118]
           :info    [90 218 255]}
    :lines {:subtle [28 52 62]
            :normal [42 78 90]
            :strong [72 132 142]
            :focus  [72 248 164]}
    :paints {:neutral {:solid {:bg [38 68 78]   :fg [230 250 245] :border [66 112 124]}
                       :soft  {:bg [20 36 44]   :fg [190 226 220] :border [38 68 78]}
                       :plain {:bg nil          :fg [176 218 210] :border nil}}
             :accent  {:solid {:bg [26 168 108] :fg [8 16 14]     :border [72 248 164]}
                       :soft  {:bg [16 54 44]   :fg [108 252 182] :border [36 118 88]}
                       :plain {:bg nil          :fg [72 248 164]  :border nil}}
             :success {:solid {:bg [34 162 82]  :fg [8 16 12]     :border [98 246 136]}
                       :soft  {:bg [18 52 34]   :fg [124 250 156] :border [40 112 66]}
                       :plain {:bg nil          :fg [98 246 136]  :border nil}}
             :warning {:solid {:bg [198 152 24] :fg [14 14 10]    :border [255 212 88]}
                       :soft  {:bg [56 46 16]   :fg [255 220 112] :border [124 98 34]}
                       :plain {:bg nil          :fg [255 212 88]  :border nil}}
             :danger  {:solid {:bg [196 48 68]  :fg [255 245 246] :border [255 102 118]}
                       :soft  {:bg [62 22 30]   :fg [255 142 154] :border [134 46 60]}
                       :plain {:bg nil          :fg [255 102 118] :border nil}}
             :info    {:solid {:bg [24 134 182] :fg [242 252 255] :border [90 218 255]}
                       :soft  {:bg [16 48 68]   :fg [132 226 255] :border [38 102 138]}
                       :plain {:bg nil          :fg [90 218 255]  :border nil}}}
    :radius {:none 0 :control 4 :surface 6 :editorial 8 :pill 999 :round 999}}})

(defn get-theme [id]
  (get systems (or id :loom) (:loom systems)))

(defn rgb->argb
  "Pack `[r g b]` + alpha (0..255) into a 32-bit 0xAARRGGBB integer."
  ([rgb] (rgb->argb rgb 255))
  ([rgb a]
   (if (nil? rgb)
     0
     (let [r (nth rgb 0)
           g (nth rgb 1)
           b (nth rgb 2)]
       (+ (* (int a) 16777216)
          (* (int r) 65536)
          (* (int g) 256)
          (int b))))))

(def ^:private hex-digits "0123456789abcdef")

(defn- byte->hex [n]
  (let [v (max 0 (min 255 (int n)))]
    (str (subs hex-digits (quot v 16) (+ 1 (quot v 16)))
         (subs hex-digits (rem v 16) (+ 1 (rem v 16))))))

(defn rgb->hex [rgb]
  (if (nil? rgb)
    "transparent"
    (str "#" (byte->hex (nth rgb 0)) (byte->hex (nth rgb 1)) (byte->hex (nth rgb 2)))))

(defn rgb->ansi-fg [rgb]
  (if (nil? rgb)
    ""
    (str "38;2;" (nth rgb 0) ";" (nth rgb 1) ";" (nth rgb 2))))

(defn rgb->ansi-bg [rgb]
  (if (nil? rgb)
    ""
    (str "48;2;" (nth rgb 0) ";" (nth rgb 1) ";" (nth rgb 2))))

(defn resolve-paint
  "Resolve `[tone weight]` or `:tone` against `theme` -> `{:bg rgb :fg rgb :border rgb}`."
  [theme tone weight]
  (let [t (or tone :neutral)
        w (or weight :soft)]
    (or (get-in theme [:paints t w])
        (get-in theme [:paints :neutral :soft]))))

(defn resolve-node-colors
  "Compute `{:bg rgb :fg rgb :border rgb :border-w n :radius n :bold? bool :dim? bool}`
   from Surface IR + optional Loom `:paint`/`:data-paint` + interactive flags."
  [theme ir focused? hovered?]
  (let [surf    (:surface ir)
        paint   (:paint ir)
        tone    (:tone ir)
        weight  (or (:weight ir) (if (and tone (or (:pill ir) (= (:radius ir) :pill))) :soft nil))
        p-spec  (cond
                  (vector? paint) (resolve-paint theme (first paint) (second paint))
                  (and tone (or weight (= surf :card) (= surf :subtle) (= (:radius ir) :pill)))
                  (resolve-paint theme tone (or weight :soft))
                  :else nil)
        base-bg (cond
                  (and p-spec (:bg p-spec)) (:bg p-spec)
                  surf (get-in theme [:surfaces surf])
                  :else nil)
        bg      (cond
                  (and hovered? base-bg) (get-in theme [:surfaces :hover] base-bg)
                  :else base-bg)
        ink-k   (:ink ir)
        fg      (cond
                  (and p-spec (:fg p-spec)) (:fg p-spec)
                  ink-k (or (get-in theme [:inks ink-k]) (get-in theme [:inks :text]))
                  tone  (or (get-in theme [:inks tone]) (get-in theme [:inks :text]))
                  :else (get-in theme [:inks :text]))
        line-k  (or (:border ir) (:line ir))
        border  (cond
                  focused? (get-in theme [:lines :focus])
                  (= line-k :none) nil
                  (and p-spec (:border p-spec)) (:border p-spec)
                  line-k (or (get-in theme [:lines line-k]) (get-in theme [:lines :subtle]))
                  (contains? #{:card :raised :subtle :field :surface} surf)
                  (get-in theme [:lines :subtle])
                  :else nil)
        border-w (cond
                   focused? 2
                   border 1
                   :else 0)
        rad-k   (:radius ir)
        radius  (cond
                  (number? rad-k) rad-k
                  (keyword? rad-k) (get-in theme [:radius rad-k] 0)
                  (= surf :card) (get-in theme [:radius :surface] 8)
                  (= surf :field) (get-in theme [:radius :control] 6)
                  :else 0)
        ty      (:type ir)
        bold?   (boolean (contains? #{:display :title :heading :mono-label :label} ty))
        dim?    (boolean (contains? #{:muted :text-3 :text-2} ink-k))]
    {:bg bg :fg fg :border border :border-w border-w
     :radius radius :bold? bold? :dim? dim? :type (or ty :body)}))

(defn theme->web-css
  "Emit CSS custom properties & base styles for `theme-id` so Web matches GUI & TUI."
  [theme-id]
  (let [th (get-theme theme-id)
        s  (:surfaces th)
        i  (:inks th)
        l  (:lines th)
        p  (:paints th)
        r  (:radius th)]
    (str
      ":root{"
      "--ec-frame:" (rgb->hex (:frame s)) ";"
      "--ec-base:" (rgb->hex (:base s)) ";"
      "--ec-sunken:" (rgb->hex (:sunken s)) ";"
      "--ec-surface:" (rgb->hex (:surface s)) ";"
      "--ec-raised:" (rgb->hex (:raised s)) ";"
      "--ec-field:" (rgb->hex (:field s)) ";"
      "--ec-hover:" (rgb->hex (:hover s)) ";"
      "--ec-selected:" (rgb->hex (:selected s)) ";"
      "--ink:" (rgb->hex (:text i)) ";"
      "--ink-2:" (rgb->hex (:text-2 i)) ";"
      "--ink-3:" (rgb->hex (:text-3 i)) ";"
      "--ink-muted:" (rgb->hex (:muted i)) ";"
      "--surface-base:" (rgb->hex (:base s)) ";"
      "--surface-card:" (rgb->hex (:card s)) ";"
      "--surface-subtle:" (rgb->hex (:subtle s)) ";"
      "--surface-raised:" (rgb->hex (:raised s)) ";"
      "--line-subtle:" (rgb->hex (:subtle l)) ";"
      "--line-normal:" (rgb->hex (:normal l)) ";"
      "--line-strong:" (rgb->hex (:strong l)) ";"
      "--line-focus:" (rgb->hex (:focus l)) ";"
      "--lm-accent:" (rgb->hex (:accent i)) ";"
      "--lm-accent-soft:" (rgb->hex (get-in p [:accent :soft :bg])) ";"
      "--lm-accent-ink:" (rgb->hex (get-in p [:accent :soft :fg])) ";"
      "--lm-accent-line:" (rgb->hex (get-in p [:accent :soft :border])) ";"
      "--r-control:" (:control r) "px;"
      "--r-surface:" (:surface r) "px;"
      "}"
      "*{box-sizing:border-box;}"
      "html,body{margin:0;padding:0;height:100%;background:var(--ec-base);color:var(--ink);"
      "font:13.5px/1.5 ui-sans-serif,system-ui,-apple-system,sans-serif;}"
      "#ec-live-root{height:100%;display:flex;flex-direction:column;}"
      "button{font:inherit;color:inherit;cursor:pointer;background:var(--ec-surface);"
      "border:1px solid var(--line-normal);border-radius:var(--r-control);padding:4px 10px;}"
      "button:hover{background:var(--ec-hover);}"
      "textarea,input[type=text]{font:13px/1.5 ui-monospace,'JetBrains Mono',Menlo,monospace;"
      "background:var(--ec-field);color:var(--ink);border:1px solid var(--line-normal);"
      "border-radius:var(--r-control);padding:10px;outline:none;resize:none;width:100%;}"
      "textarea:focus,input[type=text]:focus{border-color:var(--line-focus);}"
      "pre,code{font-family:ui-monospace,'JetBrains Mono',Menlo,monospace;}"
      "[data-ec-paint=accent-solid]{background:" (rgb->hex (get-in p [:accent :solid :bg])) "!important;"
      "color:" (rgb->hex (get-in p [:accent :solid :fg])) "!important;"
      "border-color:" (rgb->hex (get-in p [:accent :solid :border])) "!important;}"
      "[data-ec-paint=accent-soft]{background:" (rgb->hex (get-in p [:accent :soft :bg])) "!important;"
      "color:" (rgb->hex (get-in p [:accent :soft :fg])) "!important;"
      "border-color:" (rgb->hex (get-in p [:accent :soft :border])) "!important;}"
      "[data-ec-paint=success-soft]{background:" (rgb->hex (get-in p [:success :soft :bg])) "!important;"
      "color:" (rgb->hex (get-in p [:success :soft :fg])) "!important;"
      "border-color:" (rgb->hex (get-in p [:success :soft :border])) "!important;}"
      "[data-ec-paint=warning-soft]{background:" (rgb->hex (get-in p [:warning :soft :bg])) "!important;"
      "color:" (rgb->hex (get-in p [:warning :soft :fg])) "!important;"
      "border-color:" (rgb->hex (get-in p [:warning :soft :border])) "!important;}"
      "[data-ec-paint=danger-soft]{background:" (rgb->hex (get-in p [:danger :soft :bg])) "!important;"
      "color:" (rgb->hex (get-in p [:danger :soft :fg])) "!important;"
      "border-color:" (rgb->hex (get-in p [:danger :soft :border])) "!important;}"
      "[data-ec-paint=info-soft]{background:" (rgb->hex (get-in p [:info :soft :bg])) "!important;"
      "color:" (rgb->hex (get-in p [:info :soft :fg])) "!important;"
      "border-color:" (rgb->hex (get-in p [:info :soft :border])) "!important;}"
      "[data-ec-paint=neutral-soft]{background:" (rgb->hex (get-in p [:neutral :soft :bg])) "!important;"
      "color:" (rgb->hex (get-in p [:neutral :soft :fg])) "!important;"
      "border-color:" (rgb->hex (get-in p [:neutral :soft :border])) "!important;}"
      "[data-ec-scroll]{overflow:auto;min-height:0;min-width:0;}")))
