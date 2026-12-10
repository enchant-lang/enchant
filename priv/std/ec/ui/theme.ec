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
    ;; shadcn/ui New York (Zinc Dark) surface ladder: deep neutral charcoal + crisp 1px zinc-800 hairlines
    :surfaces {:frame    [9 9 11]
               :base     [9 9 11]
               :sunken   [24 24 27]
               :inset    [28 28 32]
               :surface  [13 13 16]
               :card     [13 13 16]
               :subtle   [18 18 21]
               :raised   [24 24 27]
               :overlay  [14 14 17]
               :field    [9 9 11]
               :hover    [39 39 42]
               :selected [39 39 42]
               :plain    nil}
    :inks {:text    [250 250 250]
           :text-2  [161 161 170]
           :text-3  [113 113 122]
           :muted   [161 161 170]
           :accent  [250 250 250]
           :success [110 231 183]
           :warning [252 211 77]
           :danger  [252 165 165]
           :info    [125 211 252]}
    :lines {:subtle [39 39 42]
            :normal [54 54 60]
            :strong [82 82 91]
            :focus  [212 212 216]}
    :paints {:neutral {:solid   {:bg [250 250 250] :fg [9 9 11]      :border [250 250 250]}
                       :soft    {:bg [39 39 42]    :fg [250 250 250] :border [54 54 60]}
                       :outline {:bg [9 9 11]      :fg [244 244 245] :border [39 39 42]}
                       :plain   {:bg nil           :fg [161 161 170] :border nil}}
             :accent  {:solid   {:bg [250 250 250] :fg [9 9 11]      :border [228 228 231]}
                       :soft    {:bg [39 39 42]    :fg [250 250 250] :border [63 63 70]}
                       :outline {:bg [9 9 11]      :fg [250 250 250] :border [63 63 70]}
                       :plain   {:bg nil           :fg [250 250 250] :border nil}}
             :success {:solid   {:bg [16 185 129]  :fg [9 9 11]      :border [52 211 153]}
                       :soft    {:bg [10 38 28]    :fg [110 231 183] :border [20 83 60]}
                       :outline {:bg [9 9 11]      :fg [110 231 183] :border [20 83 60]}
                       :plain   {:bg nil           :fg [110 231 183] :border nil}}
             :warning {:solid   {:bg [245 158 11]  :fg [9 9 11]      :border [251 191 36]}
                       :soft    {:bg [42 29 10]    :fg [252 211 77]  :border [88 60 18]}
                       :outline {:bg [9 9 11]      :fg [252 211 77]  :border [88 60 18]}
                       :plain   {:bg nil           :fg [252 211 77]  :border nil}}
             :danger  {:solid   {:bg [220 38 38]   :fg [250 250 250] :border [239 68 68]}
                       :soft    {:bg [48 16 20]    :fg [252 165 165] :border [104 30 36]}
                       :outline {:bg [9 9 11]      :fg [252 165 165] :border [104 30 36]}
                       :plain   {:bg nil           :fg [252 165 165] :border nil}}
             :info    {:solid   {:bg [56 189 248]  :fg [9 9 11]      :border [125 211 252]}
                       :soft    {:bg [14 34 50]    :fg [125 211 252] :border [28 68 100]}
                       :outline {:bg [9 9 11]      :fg [125 211 252] :border [28 68 100]}
                       :plain   {:bg nil           :fg [125 211 252] :border nil}}}
    :radius {:none 0 :control 6 :surface 8 :editorial 12 :pill 999 :round 999}}

   :ledger
   {:id :ledger
    :name "Ledger"
    :mode :light
    ;; shadcn/ui New York (Zinc Light): crisp pure white + zinc-100 muted + zinc-200 1px borders + zinc-900 primary
    :surfaces {:frame    [250 250 250]
               :base     [250 250 250]
               :sunken   [244 244 245]
               :inset    [244 244 245]
               :surface  [255 255 255]
               :card     [255 255 255]
               :subtle   [250 250 250]
               :raised   [255 255 255]
               :overlay  [255 255 255]
               :field    [255 255 255]
               :hover    [244 244 245]
               :selected [255 255 255]
               :plain    nil}
    :inks {:text    [9 9 11]
           :text-2  [82 82 91]
           :text-3  [113 113 122]
           :muted   [113 113 122]
           :accent  [24 24 27]
           :success [5 122 85]
           :warning [161 98 7]
           :danger  [220 38 38]
           :info    [3 105 161]}
    :lines {:subtle [228 228 231]
            :normal [212 212 216]
            :strong [161 161 170]
            :focus  [24 24 27]}
    :paints {:neutral {:solid   {:bg [24 24 27]    :fg [250 250 250] :border [24 24 27]}
                       :soft    {:bg [244 244 245] :fg [24 24 27]    :border [228 228 231]}
                       :outline {:bg [255 255 255] :fg [24 24 27]    :border [228 228 231]}
                       :plain   {:bg nil           :fg [113 113 122] :border nil}}
             :accent  {:solid   {:bg [24 24 27]    :fg [250 250 250] :border [24 24 27]}
                       :soft    {:bg [244 244 245] :fg [9 9 11]      :border [212 212 216]}
                       :outline {:bg [255 255 255] :fg [9 9 11]      :border [212 212 216]}
                       :plain   {:bg nil           :fg [24 24 27]    :border nil}}
             :success {:solid   {:bg [5 150 105]   :fg [255 255 255] :border [4 120 87]}
                       :soft    {:bg [236 253 245] :fg [6 95 70]     :border [167 243 208]}
                       :outline {:bg [255 255 255] :fg [6 95 70]     :border [167 243 208]}
                       :plain   {:bg nil           :fg [5 122 85]    :border nil}}
             :warning {:solid   {:bg [217 119 6]   :fg [255 255 255] :border [180 83 9]}
                       :soft    {:bg [255 251 235] :fg [146 64 14]   :border [253 230 138]}
                       :outline {:bg [255 255 255] :fg [146 64 14]   :border [253 230 138]}
                       :plain   {:bg nil           :fg [161 98 7]    :border nil}}
             :danger  {:solid   {:bg [220 38 38]   :fg [250 250 250] :border [185 28 28]}
                       :soft    {:bg [254 242 242] :fg [153 27 27]   :border [254 202 202]}
                       :outline {:bg [255 255 255] :fg [185 28 28]   :border [254 202 202]}
                       :plain   {:bg nil           :fg [220 38 38]   :border nil}}
             :info    {:solid   {:bg [2 132 199]   :fg [255 255 255] :border [3 105 161]}
                       :soft    {:bg [240 249 255] :fg [7 89 133]    :border [186 230 253]}
                       :outline {:bg [255 255 255] :fg [7 89 133]    :border [186 230 253]}
                       :plain   {:bg nil           :fg [3 105 161]   :border nil}}}
    :radius {:none 0 :control 6 :surface 8 :editorial 12 :pill 999 :round 999}}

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
    :paints {:neutral {:solid   {:bg [38 68 78]   :fg [230 250 245] :border [66 112 124]}
                       :soft    {:bg [20 36 44]   :fg [190 226 220] :border [38 68 78]}
                       :outline {:bg [10 17 22]   :fg [190 226 220] :border [38 68 78]}
                       :plain   {:bg nil          :fg [176 218 210] :border nil}}
             :accent  {:solid   {:bg [26 168 108] :fg [8 16 14]     :border [72 248 164]}
                       :soft    {:bg [16 54 44]   :fg [108 252 182] :border [36 118 88]}
                       :outline {:bg [10 17 22]   :fg [72 248 164]  :border [36 118 88]}
                       :plain   {:bg nil          :fg [72 248 164]  :border nil}}
             :success {:solid   {:bg [34 162 82]  :fg [8 16 12]     :border [98 246 136]}
                       :soft    {:bg [18 52 34]   :fg [124 250 156] :border [40 112 66]}
                       :outline {:bg [10 17 22]   :fg [98 246 136]  :border [40 112 66]}
                       :plain   {:bg nil          :fg [98 246 136]  :border nil}}
             :warning {:solid   {:bg [198 152 24] :fg [14 14 10]    :border [255 212 88]}
                       :soft    {:bg [56 46 16]   :fg [255 220 112] :border [124 98 34]}
                       :outline {:bg [10 17 22]   :fg [255 212 88]  :border [124 98 34]}
                       :plain   {:bg nil          :fg [255 212 88]  :border nil}}
             :danger  {:solid   {:bg [196 48 68]  :fg [255 245 246] :border [255 102 118]}
                       :soft    {:bg [62 22 30]   :fg [255 142 154] :border [134 46 60]}
                       :outline {:bg [10 17 22]   :fg [255 102 118] :border [134 46 60]}
                       :plain   {:bg nil          :fg [255 102 118] :border nil}}
             :info    {:solid   {:bg [24 134 182] :fg [242 252 255] :border [90 218 255]}
                       :soft    {:bg [16 48 68]   :fg [132 226 255] :border [38 102 138]}
                       :outline {:bg [10 17 22]   :fg [90 218 255]  :border [38 102 138]}
                       :plain   {:bg nil          :fg [90 218 255]  :border nil}}}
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
                  ;; Only clickable controls (buttons, tabs, checkboxes, etc.) change bg on hover;
                  ;; text fields (`:surface :field`) & static panels keep a steady background!
                  (and hovered?
                       (:clickable? ir)
                       (not= surf :field)
                       (not= (second (or paint [])) :solid))
                  (get-in theme [:surfaces :hover] base-bg)
                  :else base-bg)
        ink-k   (:ink ir)
        fg      (cond
                  (and hovered? (nil? base-bg) (= (second (or paint [])) :plain))
                  (get-in theme [:inks :text])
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
                  (contains? #{:card :raised :subtle :field :surface :selected} surf)
                  (get-in theme [:lines :subtle])
                  :else nil)
        border-w (cond
                   focused? 1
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
      "[data-ec-paint=neutral-outline]{background:" (rgb->hex (get-in p [:neutral :outline :bg])) "!important;"
      "color:" (rgb->hex (get-in p [:neutral :outline :fg])) "!important;"
      "border-color:" (rgb->hex (get-in p [:neutral :outline :border])) "!important;}"
      "[data-ec-scroll]{overflow:auto;min-height:0;min-width:0;}")))
