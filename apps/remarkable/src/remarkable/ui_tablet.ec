(ns remarkable.ui-tablet
  "Decluttered Xochitl-Style E-Ink Interface for Enchant Paper.

   Design principles:
     - 94%+ pure archival paper canvas (100% when the slim 76px left rail
       collapses to its single quiet top-left corner dot, just like xochitl).
     - Zero permanent top bar and zero heavy footer bar.
     - Bullet Journal (`:bujo`) is the default home: each bullet row is its own
       `ui.render.delta` region so 1-tap signifier cycles (`• × > < ~`) and
       handwritten proofreader gestures (`✓ — > ○`) trigger surgical single-row
       flashless `:gl16` repaints.
     - Unified Library surfaces `.ec.org` notebooks, native xochitl `.rm`/PDFs,
       and Prism/Calibre Reading PDFs in one calm list."
  (:require [clojure.string :as str]
            [remarkable.bujo :as bujo]
            [remarkable.eink :as eink]
            [remarkable.ink :as ink]
            [remarkable.org :as porg]
            [remarkable.store :as store]))

(def rail-width 76)

(defn metrics
  "Compute crisp xochitl-proportioned layout metrics for `(w, h, rail-open?)`."
  [w h rail-open?]
  (let [rx (if rail-open? rail-width 0)
        pad-x (max 44 (quot (- w rx) 16))
        content-x (+ rx pad-x)
        content-w (- w rx (* 2 pad-x))
        top-y 36
        hdr-h 84
        body-y (+ top-y hdr-h 12)
        body-h (- h body-y 36)]
    {:w w :h h
     :rail-open? (boolean rail-open?)
     :rail-w (if rail-open? rail-width 0)
     :content-x content-x
     :content-w content-w
     :top-y top-y
     :hdr-h hdr-h
     :body-y body-y
     :body-h body-h}))

(defn inside? [r x y]
  (and r
       (>= x (:x r)) (< x (+ (:x r) (:w r)))
       (>= y (:y r)) (< y (+ (:y r) (:h r)))))

(defn- centered-text [rx ry rw rh s col font px]
  (let [m (eink/measure-text s font px)
        tx (+ rx (quot (- rw (:w m)) 2))
        ty (+ ry (quot (- rh (:h m)) 2))]
    [:text tx ty s col font px]))

(defn- pen-short-label [tool]
  (case tool
    :fineliner   "Fine"
    :fountain    "Fntn"
    :indigo      "Ind"
    :highlighter "Mark"
    :eraser      "Eras"
    :tap         "Tap"
    "Fine"))

(defn next-pen-tool [tool]
  (case tool
    :fineliner   :fountain
    :fountain    :indigo
    :indigo      :highlighter
    :highlighter :tap
    :tap         :fineliner
    :fineliner))

;; ── Crisp Xochitl Minimalist Vector Icons (Zero Font-Tofu!) ──────────────

(defn- rail-icon-ops
  "Render razor-sharp geometric line-art icons using anti-aliased `ec.gfx`
   primitives so the slim Xochitl rail never depends on Unicode font coverage."
  [icon cx cy col]
  (let [s 1.6]
    (case icon
      :collapse
      [[:stroke (+ cx 4) (- cy 8) (- cx 5) cy s col]
       [:stroke (- cx 5) cy (+ cx 4) (+ cy 8) s col]]

      :expand
      [[:fill (- cx 10) (- cy 7) 20 2 col]
       [:fill (- cx 10) (- cy 1) 20 2 col]
       [:fill (- cx 10) (+ cy 5) 20 2 col]]

      :bujo
      [[:circle (- cx 8) (- cy 7) 2.8 col]
       [:fill (- cx 1) (- cy 8) 12 2 col]
       [:circle (- cx 8) cy 2.8 col]
       [:fill (- cx 1) (- cy 1) 12 2 col]
       [:circle (- cx 8) (+ cy 7) 2.8 col]
       [:fill (- cx 1) (+ cy 6) 12 2 col]]

      :library
      [[:round-rect (- cx 11) (- cy 9) 10 18 2 0 col 2]
       [:round-rect (+ cx 1) (- cy 9) 10 18 2 0 col 2]
       [:fill (- cx 8) (- cy 4) 4 1 col]
       [:fill (- cx 8) cy 4 1 col]
       [:fill (+ cx 4) (- cy 4) 4 1 col]]

      :sheet
      (vec (for [dy [-7 0 7] dx [-7 0 7]]
             [:circle (+ cx dx) (+ cy dy) 1.9 col]))

      :pen
      [[:stroke (- cx 8) (+ cy 9) (+ cx 7) (- cy 8) 2.2 col]
       [:stroke (- cx 9) (+ cy 10) (- cx 5) (+ cy 9) 1.5 col]
       [:stroke (+ cx 4) (- cy 9) (+ cx 9) (- cy 4) 1.8 col]]

      :eraser
      [[:stroke (- cx 8) (+ cy 4) (+ cx 1) (- cy 7) 2.0 col]
       [:stroke (+ cx 1) (- cy 7) (+ cx 10) (+ cy 1) 2.0 col]
       [:stroke (+ cx 10) (+ cy 1) (+ cx 1) (+ cy 9) 2.0 col]
       [:stroke (- cx 8) (+ cy 4) (+ cx 1) (+ cy 9) 2.0 col]
       [:fill (- cx 10) (+ cy 9) 20 2 col]]

      :undo
      [[:stroke (- cx 8) (- cy 2) (+ cx 4) (- cy 2) 1.8 col]
       [:stroke (+ cx 4) (- cy 2) (+ cx 8) (+ cy 3) 1.8 col]
       [:stroke (+ cx 8) (+ cy 3) (+ cx 4) (+ cy 8) 1.8 col]
       [:stroke (- cx 2) (+ cy 8) (+ cx 4) (+ cy 8) 1.8 col]
       [:stroke (- cx 8) (- cy 2) (- cx 3) (- cy 7) 1.8 col]
       [:stroke (- cx 8) (- cy 2) (- cx 3) (+ cy 3) 1.8 col]]

      :redo
      [[:stroke (+ cx 8) (- cy 2) (- cx 4) (- cy 2) 1.8 col]
       [:stroke (- cx 4) (- cy 2) (- cx 8) (+ cy 3) 1.8 col]
       [:stroke (- cx 8) (+ cy 3) (- cx 4) (+ cy 8) 1.8 col]
       [:stroke (+ cx 2) (+ cy 8) (- cx 4) (+ cy 8) 1.8 col]
       [:stroke (+ cx 8) (- cy 2) (+ cx 3) (- cy 7) 1.8 col]
       [:stroke (+ cx 8) (- cy 2) (+ cx 3) (+ cy 3) 1.8 col]]

      :tame
      [[:stroke cx (- cy 10) (+ cx 3) (- cy 3) 1.7 col]
       [:stroke (+ cx 3) (- cy 3) (+ cx 10) cy 1.7 col]
       [:stroke (+ cx 10) cy (+ cx 3) (+ cy 3) 1.7 col]
       [:stroke (+ cx 3) (+ cy 3) cx (+ cy 10) 1.7 col]
       [:stroke cx (+ cy 10) (- cx 3) (+ cy 3) 1.7 col]
       [:stroke (- cx 3) (+ cy 3) (- cx 10) cy 1.7 col]
       [:stroke (- cx 10) cy (- cx 3) (- cy 3) 1.7 col]
       [:stroke (- cx 3) (- cy 3) cx (- cy 10) 1.7 col]]

      :clean
      [[:stroke (- cx 7) (- cy 5) (+ cx 6) (- cy 5) 1.8 col]
       [:stroke (+ cx 6) (- cy 5) (+ cx 9) cy 1.8 col]
       [:stroke (+ cx 7) (+ cy 5) (- cx 6) (+ cy 5) 1.8 col]
       [:stroke (- cx 6) (+ cy 5) (- cx 9) cy 1.8 col]
       [:stroke (+ cx 6) (- cy 5) (+ cx 2) (- cy 9) 1.8 col]
       [:stroke (- cx 6) (+ cy 5) (- cx 2) (+ cy 9) 1.8 col]]

      :close
      [[:stroke (- cx 6) (- cy 6) (+ cx 6) (+ cy 6) 1.8 col]
       [:stroke (+ cx 6) (- cy 6) (- cx 6) (+ cy 6) 1.8 col]]

      :mood
      [[:stroke cx (- cy 7) (+ cx 7) cy 1.7 col]
       [:stroke (+ cx 7) cy cx (+ cy 7) 1.7 col]
       [:stroke cx (+ cy 7) (- cx 7) cy 1.7 col]
       [:stroke (- cx 7) cy cx (- cy 7) 1.7 col]]

      [])))

;; ── Slim Collapsible Xochitl Left Tool Rail ──────────────────────────────

(defn- rail-regions [st pal m tame-count]
  (if-not (:rail-open? m)
    ;; Collapsed: one quiet 54x54 corner handle — 100% pure writing canvas!
    [{:id :rail-collapsed
      :x 14 :y 14 :w 54 :h 54 :bg (:paper pal)
      :ops (into [[:round-rect 14 14 54 54 27 (:rail pal) (:rule pal) 1]]
                 (rail-icon-ops :expand 41 41 (:ink pal)))
      :hits [{:x 0 :y 0 :w 78 :h 78 :action [:toggle-rail]}]}]
    (let [{:keys [h]} m
          rw rail-width
          view (:view st)
          tool (:tool st)
          tame-open? (:tame-open? st)
          btn (fn [y icon-or-txt sub active? action badge?]
                (let [bx 8 bw (- rw 16) bh 66
                      cx (+ bx (quot bw 2))
                      cy (+ y (if sub 22 33))
                      col (if active? (:accent pal) (:ink pal))]
                  {:ops (cond-> []
                          active? (conj [:round-rect bx y bw bh 14 (:accent-soft pal) (:accent pal) 2])
                          (keyword? icon-or-txt) (into (rail-icon-ops icon-or-txt cx cy col))
                          (string? icon-or-txt)  (conj (centered-text bx (+ y (if sub 4 0)) bw (if sub 42 bh)
                                                                      icon-or-txt col :sans-bold 24))
                          sub     (conj (centered-text bx (+ y 42) bw 20 sub
                                                       (if active? (:accent pal) (:muted pal)) :sans 15))
                          badge?  (conj [:circle (+ bx bw -10) (+ y 12) 5.5 (:todo pal)]))
                   :hit {:x 0 :y (- y 4) :w rw :h (+ bh 8) :action action}}))
          items [(btn 18  :collapse nil                 false                [:toggle-rail]    false)
                 (btn 108 :bujo     "BuJo"              (= view :bujo)       [:nav :bujo]      false)
                 (btn 184 :library  "Lib"               (or (= view :library) (= view :notebook) (= view :rm-doc))
                                                                             [:nav :library]   false)
                 (btn 260 :sheet    "Sheet"             (= view :scratch)    [:nav :scratch]   false)
                 ;; Tools group
                 (btn 368 :pen      (pen-short-label tool) (and (not= tool :tap) (not= tool :eraser))
                                                                             [:cycle-tool]     false)
                 (btn 444 :eraser   "Erase"             (= tool :eraser)     [:toggle-eraser]  false)
                 (btn 520 :undo     "Undo"              false                [:undo]           false)
                 (btn 596 :redo     "Redo"              false                [:redo]           false)
                 ;; Bottom utility group
                 (btn (- h 254) "Aa"   "Read"           (some? (:ocr-text st)) [:read-ink]     false)
                 (btn (- h 176) :tame  "TAME"           tame-open?           [:toggle-tame]    (pos? tame-count))
                 (btn (- h 98)  :clean "Clean"          false                [:clean-refresh]  false)]
          ops (-> [[:fill (dec rw) 0 1 h (:rule-soft pal)]
                   [:fill 16 346 (- rw 32) 1 (:rule pal)]
                   [:fill 16 (- h 274) (- rw 32) 1 (:rule pal)]]
                  (into (mapcat :ops items)))
          hits (mapv :hit items)]
      [{:id :xochitl-rail
        :x 0 :y 0 :w rw :h h :bg (:rail pal)
        :ops ops :hits hits}])))

;; ── Bullet Journal ("Today") View — Fast, Tactile, Uncluttered ───────────

(defn- bujo-header-region [st vm pal m]
  (let [{:keys [content-x content-w top-y hdr-h]} m
        horizon (:horizon vm)
        title (case horizon
                :today   "Today"
                :weekly  "This Week"
                :monthly "This Month"
                :future  "Future Log"
                "All Bullets")
        progress (str (:done-count vm) " / " (:total-actions vm) " done"
                      (when (pos? (:tame-count vm))
                        (str "  ·  " (:tame-count vm) " T.A.M.E.")))
        clock (:clock st)
        clock-w (eink/text-width clock :mono 22)
        clock-x (- (+ content-x content-w) clock-w)
        tabs [[:today "Today"] [:weekly "Week"] [:monthly "Month"] [:future "Future"]]
        tab-step 106
        tabs-start (- clock-x (* (count tabs) tab-step) 24)
        tab-ops (vec (mapcat (fn [[idx [hk lbl]]]
                               (let [tx (+ tabs-start (* idx tab-step))
                                     act? (= horizon hk)
                                     lw (eink/text-width lbl (if act? :sans-bold :sans) 23)]
                                 (cond-> [[:text tx (+ top-y 18) lbl
                                           (if act? (:accent pal) (:muted pal))
                                           (if act? :sans-bold :sans) 23]]
                                   act? (conj [:fill tx (+ top-y 52) lw 3 (:accent pal)]))))
                             (map-indexed vector tabs)))
        tab-hits (vec (map-indexed
                        (fn [idx [hk _]]
                          {:x (+ tabs-start (* idx tab-step) -8)
                           :y top-y :w tab-step :h hdr-h
                           :action [:bujo-horizon hk]})
                        tabs))]
    {:id [:bujo-header horizon (:done-count vm) (:total-actions vm) (:tame-count vm) clock]
     :x content-x :y top-y :w content-w :h hdr-h :bg (:paper pal)
     :ops (-> [[:text content-x (+ top-y 2) title (:ink pal) :serif-bold 46]
               [:text (+ content-x (eink/text-width title :serif-bold 46) 22) (+ top-y 22)
                progress (:muted pal) :sans 21]
               [:text clock-x (+ top-y 20) clock (:muted pal) :mono 22]
               [:fill content-x (+ top-y hdr-h -2) content-w 1 (:rule pal)]]
              (into tab-ops))
     :hits tab-hits}))

(defn- bujo-row-region [b y pal m page-strokes top3-band?]
  (let [{:keys [content-x content-w]} m
        bid (:bujo/id b)
        sig (bujo/signifier b)
        done? (or (= (:bujo/state b) :done) (= (:bujo/state b) :irrelevant))
        top3? (= (:bujo/priority b) :top3)
        spark? (= (:bujo/priority b) :spark)
        text-x (+ content-x 66)
        right-ctrl-w 98
        text-w (- content-w 66 right-ctrl-w)
        lines (eink/wrap-words (:bujo/text b) :serif 27 text-w)
        lh (+ (eink/line-height :serif 27) 8)
        row-h (max 64 (+ (* (count lines) lh) 22))
        sig-col (cond
                  (= (:bujo/state b) :done) (:done pal)
                  (= (:bujo/state b) :irrelevant) (:muted pal)
                  (= (:bujo/kind b) :mood) (:todo pal)
                  top3? (:accent pal)
                  :else (:ink pal))
        txt-col (if done? (:muted pal) (:ink pal))
        star-x (- (+ content-x content-w) 94)
        mig-x  (- (+ content-x content-w) 44)
        band-strokes (filterv (fn [s]
                                (let [[_ sy _ sh] (:bbox s)]
                                  (and (< sy (+ y row-h)) (> (+ sy sh) y))))
                              page-strokes)
        ops (cond-> []
              top3-band? (conj [:fill content-x (+ y 10) 4 (- row-h 20) (:accent pal)])
              (= (:bujo/kind b) :mood) (into (rail-icon-ops :mood (+ content-x 26) (+ y 30) sig-col))
              (not= (:bujo/kind b) :mood) (conj [:text (+ content-x 18) (+ y 14) sig sig-col :mono-bold 30])
              true (into (map-indexed
                           (fn [i line]
                             [:text text-x (+ y 14 (* i lh)) line txt-col :serif 27])
                           lines))
              ;; Strike line across irrelevant bullets
              (= (:bujo/state b) :irrelevant)
              (conj [:fill text-x (+ y 30) (min text-w (eink/text-width (first lines) :serif 27)) 2 (:muted pal)])
              ;; Quiet right controls: Top-3 star + quick-migrate chevron
              true (conj [:text star-x (+ y 16) (cond top3? "*" spark? "!" :else "·")
                          (if (or top3? spark?) (:todo pal) (:rule pal)) :mono-bold 26]
                         [:text mig-x (+ y 16) ">" (:muted pal) :mono 24]
                         [:fill (+ content-x 66) (+ y row-h -1) (- content-w 66) 1 (:rule-soft pal)])
              (seq band-strokes) (conj [:strokes band-strokes]))
        hits [{:x content-x :y y :w 66 :h row-h :action [:bujo-cycle bid]}
              {:x (- star-x 12) :y y :w 48 :h row-h :action [:bujo-top3 bid]}
              {:x (- mig-x 10)  :y y :w 52 :h row-h :action [:bujo-migrate bid]}
              ;; Whole row body carries gesture-target metadata so ✓ — > ○ apply cleanly!
              {:x text-x :y y :w text-w :h row-h :action [:bujo-gesture-target bid]}]]
    {:id [:bujo-row bid (:bujo/state b) (:bujo/priority b) (:bujo/horizon b) (:bujo/text b)]
     :x content-x :y y :w content-w :h row-h :bg (:paper pal)
     :anchor (str "bujo:" bid)
     :ops ops :hits hits}))

(defn- bujo-scene-parts [st store-h ink-h pal m]
  (let [{:keys [content-x content-w body-y body-h]} m
        horizon (or (:horizon st) :today)
        vm (bujo/view-model store-h horizon)
        doc-key (str "bujo:" (name horizon))
        page-strokes (if ink-h (ink/strokes-for ink-h doc-key 0) [])
        hdr (bujo-header-region st vm pal m)
        max-list-y (+ body-y (quot (* body-h 62) 100))
        ;; Layout Top-3 first, then remaining bullets
        [row-regions cur-y]
        (let [ordered (concat (map #(vector % true) (:top3 vm))
                              (map #(vector % false) (:items vm)))]
          (loop [xs ordered y body-y out []]
            (if (or (empty? xs) (> y max-list-y))
              [out y]
              (let [[b t3?] (first xs)
                    reg (bujo-row-region b y pal m page-strokes t3?)]
                (recur (rest xs) (+ y (:h reg)) (conj out reg))))))
        ;; Quiet open rapid-log lined paper zone below bullets for freehand ink!
        paper-y (+ cur-y 18)
        paper-h (max 160 (- (+ body-y body-h) paper-y))
        paper-strokes (filterv (fn [s]
                                 (let [[_ sy _ sh] (:bbox s)]
                                   (and (< sy (+ paper-y paper-h)) (> (+ sy sh) paper-y))))
                               page-strokes)
        paper-reg {:id [:bujo-paper horizon (count paper-strokes)]
                   :x content-x :y paper-y :w content-w :h paper-h :bg (:paper pal)
                   :anchor "bujo:rapid-log"
                   :ops (cond-> [[:text content-x (+ paper-y 4)
                                  "Rapid log · write freely, or draw a check, strike, >, or circle on any bullet"
                                  (:muted pal) :serif-italic 20]
                                 [:lined-paper content-x (+ paper-y 32) content-w (- paper-h 36) 52 (:line pal)]]
                          (seq paper-strokes) (conj [:strokes paper-strokes]))
                   :hits []}]
    {:regions (into [hdr] (conj row-regions paper-reg))
     :tame-count (:tame-count vm)
     :tame-items (:tame-pressure vm)
     :total-pages 1}))

;; ── T.A.M.E. Slide-Over Ritual Drawer (O(Δ) DBSP) ────────────────────────

(defn- tame-drawer-region [tame-items pal m]
  (let [{:keys [w h]} m
        dw 540
        dx (- w dw 20)
        dy 24
        dh (- h 48)
        header-ops (into [[:round-rect dx dy dw dh 16 (:paper pal) (:ink pal) 2]
                          [:text (+ dx 28) (+ dy 26) "T.A.M.E. Review" (:ink pal) :serif-bold 34]
                          [:text (+ dx 28) (+ dy 70) "Tidy · Acknowledge · Migrate · Enact" (:muted pal) :serif-italic 21]
                          [:round-rect (+ dx dw -64) (+ dy 24) 44 44 10 (:surface pal) (:rule pal) 1]
                          [:fill (+ dx 24) (+ dy 108) (- dw 48) 1 (:rule pal)]]
                         (rail-icon-ops :close (+ dx dw -42) (+ dy 46) (:ink pal)))
        close-hit {:x (+ dx dw -76) :y dy :w 76 :h 90 :action [:toggle-tame]}]
    (if (empty? tame-items)
      {:id :tame-drawer-empty
       :x dx :y dy :w dw :h dh :bg (:paper pal)
       :ops (conj header-ops
                  [:text (+ dx 28) (+ dy 146) "All clear — no stale open tasks." (:done pal) :serif 26])
       :hits [close-hit]}
      (let [[item-ops item-hits]
            (loop [xs (take 6 tame-items) y (+ dy 126) ops [] hits []]
              (if (empty? xs)
                [ops hits]
                (let [it (first xs)
                      bid (:id it)
                      age (:age-days it)
                      lines (take 2 (eink/wrap-words (:text it) :serif 23 (- dw 56)))
                      text-h (* (max 1 (count lines)) 30)
                      by (+ y 28 text-h 10)
                      btns [[:done   "× Done"  0]
                            [:keep   "• Today" 118]
                            [:weekly "> Week"  236]
                            [:drop   "~ Drop"  354]]
                      b-ops (mapcat (fn [[dec lbl ox]]
                                      [[:round-rect (+ dx 28 ox) by 108 42 8 (:surface pal) (:rule pal) 1]
                                       (centered-text (+ dx 28 ox) by 108 42 lbl (:ink pal) :sans 19)])
                                    btns)
                      b-hits (map (fn [[dec _ ox]]
                                    {:x (+ dx 28 ox) :y (- by 4) :w 108 :h 50 :action [:tame-act bid dec]})
                                  btns)
                      row-ops (-> [[:text (+ dx 28) y (str bid " · " age "d open") (:todo pal) :mono 18]]
                                  (into (map-indexed (fn [i l] [:text (+ dx 28) (+ y 26 (* i 30)) l (:ink pal) :serif 23]) lines))
                                  (into b-ops)
                                  (conj [:fill (+ dx 28) (+ by 58) (- dw 56) 1 (:rule-soft pal)]))]
                  (recur (rest xs) (+ by 76) (into ops row-ops) (into hits b-hits)))))]
        {:id [:tame-drawer (mapv :id tame-items)]
         :x dx :y dy :w dw :h dh :bg (:paper pal)
         :ops (into header-ops item-ops)
         :hits (into [close-hit] item-hits)}))))

;; ── Quiet Floating OCR Promotion Pill (Only Visible When OCR Has Text) ───

(defn- ocr-pill-region [st pal m]
  (when-let [txt (:ocr-text st)]
    (when (and (not (str/blank? txt)) (not= txt "no ink on page"))
      (let [{:keys [w h content-x]} m
            ph 68
            py (- h ph 22)
            pw (min (- w content-x 28) 760)
            px (- w pw 22)
            disp (if (> (count txt) 38) (str (subs txt 0 35) "...") txt)]
        {:id [:ocr-pill txt]
         :x px :y py :w pw :h ph :bg (:paper pal)
         :ops [[:round-rect px py pw ph 14 (:surface pal) (:accent pal) 2]
               [:text (+ px 20) (+ py 20) (str "“" disp "”") (:ink pal) :serif 24]
               [:round-rect (+ px pw -226) (+ py 12) 114 44 10 (:accent-soft pal) (:accent pal) 2]
               (centered-text (+ px pw -226) (+ py 12) 114 44 "+ Action" (:accent pal) :sans-bold 20)
               [:round-rect (+ px pw -104) (+ py 12) 52 44 10 (:paper pal) (:rule pal) 1]
               (centered-text (+ px pw -104) (+ py 12) 52 44 "–" (:ink pal) :sans-bold 24)
               [:round-rect (+ px pw -46) (+ py 12) 36 44 10 (:paper pal) (:rule pal) 1]
               (centered-text (+ px pw -46) (+ py 12) 36 44 "×" (:muted pal) :sans 22)]
         :hits [{:x (+ px pw -226) :y py :w 114 :h ph :action [:promote-ocr :action]}
                {:x (+ px pw -104) :y py :w 52  :h ph :action [:promote-ocr :note]}
                {:x (+ px pw -46)  :y py :w 46  :h ph :action [:dismiss-ocr]}]}))))

;; ── Unified Library (.ec.org + Xochitl .rm/PDF + Reading PDFs) ──────────

(defn- library-scene-parts [st ink-h pal m]
  (let [{:keys [content-x content-w top-y hdr-h body-y]} m
        lib-tab (or (:lib-tab st) :notebooks)
        tabs [[:notebooks "Notebooks"] [:xochitl "Xochitl"] [:pdfs "Reading PDFs"]]
        hdr-ops (into [[:text content-x (+ top-y 2) "Library" (:ink pal) :serif-bold 46]
                       [:fill content-x (+ top-y hdr-h -2) content-w 1 (:rule pal)]]
                      (mapcat (fn [[idx [tk lbl]]]
                                (let [tx (+ content-x 230 (* idx 178))
                                      act? (= lib-tab tk)
                                      lw (eink/text-width lbl (if act? :sans-bold :sans) 23)]
                                  (cond-> [[:text tx (+ top-y 18) lbl
                                            (if act? (:accent pal) (:muted pal))
                                            (if act? :sans-bold :sans) 23]]
                                    act? (conj [:fill tx (+ top-y 52) lw 3 (:accent pal)]))))
                              (map-indexed vector tabs)))
        hdr-hits (vec (map-indexed (fn [idx [tk _]]
                                     {:x (+ content-x 220 (* idx 178)) :y top-y :w 174 :h hdr-h
                                      :action [:lib-tab tk]})
                                   tabs))
        hdr {:id [:lib-hdr lib-tab] :x content-x :y top-y :w content-w :h hdr-h
             :bg (:paper pal) :ops hdr-ops :hits hdr-hits}
        rows (case lib-tab
               :notebooks (mapv (fn [f]
                                  (let [mi (get-in st [:meta f])
                                        sc (if ink-h (:strokes (ink/doc-stats ink-h f)) 0)]
                                    {:id f :title (or (:title mi) f)
                                     :sub (str (or (:subtitle mi) f)
                                               (when (pos? sc) (str "  ·  " sc " strokes")))
                                     :action [:open-notebook f]}))
                                (:apps st))
               :xochitl   (mapv (fn [d]
                                  {:id (:id d) :title (:title d)
                                   :sub (str (str/upper-case (name (:format d))) "  ·  " (:pages d) " pages")
                                   :action [:open-xochitl d]})
                                (take 10 (:xochitl-docs st)))
               :pdfs      (mapv (fn [p]
                                  {:id (:prism/id p) :title (:prism/pdf-name p)
                                   :sub (str "From Prism " (:prism/id p) " · " (:prism/title p))
                                   :action [:open-pdf p]})
                                (:done-pdfs st))
               [])
        row-h 104
        gap 14
        body (if (empty? rows)
               [{:id [:lib-empty lib-tab] :x content-x :y (+ body-y 24) :w content-w :h 60 :bg (:paper pal)
                 :ops [[:text content-x (+ body-y 32)
                        (case lib-tab
                          :xochitl "No xochitl documents scanned yet (set EC_RM_XOCHITL_DIR on tablet)."
                          :pdfs    "No completed Prism PDFs yet."
                          "No notebooks found.")
                        (:muted pal) :serif-italic 24]]
                 :hits []}]
               (vec (map-indexed
                      (fn [i r]
                        (let [ry (+ body-y (* i (+ row-h gap)))]
                          {:id [:lib-row lib-tab i (:id r)]
                           :x content-x :y ry :w content-w :h row-h :bg (:paper pal)
                           :ops [[:round-rect content-x ry content-w row-h 12 (:surface pal) (:rule-soft pal) 1]
                                 [:text (+ content-x 26) (+ ry 20) (:title r) (:ink pal) :serif-bold 30]
                                 [:text (+ content-x 26) (+ ry 62) (:sub r) (:muted pal) :sans 20]
                                 [:text (- (+ content-x content-w) 44) (+ ry 34) ">" (:accent pal) :sans-bold 28]]
                           :hits [{:x content-x :y ry :w content-w :h row-h :action (:action r)}]}))
                      (take 10 rows))))]
    {:regions (into [hdr] body) :total-pages 1}))

;; ── Notebook (.ec.org) & Xochitl `.rm` Viewer ────────────────────────────

(defn- notebook-scene-parts [doc st ink-h pal m]
  (let [{:keys [content-x content-w top-y hdr-h body-y body-h]} m
        results (get-in st [:results (:file doc)] {})
        pages (porg/paginate doc content-w body-h results)
        total-pages (max 1 (count pages))
        page (min (max 0 (:page st)) (dec total-pages))
        blocks (nth pages page [])
        doc-key (:file doc)
        page-strokes (if ink-h (ink/strokes-for ink-h doc-key page) [])
        hdr {:id [:nb-hdr doc-key page total-pages]
             :x content-x :y top-y :w content-w :h hdr-h :bg (:paper pal)
             :ops [[:text content-x (+ top-y 2) (or (:title doc) doc-key) (:ink pal) :serif-bold 42]
                   [:text (- (+ content-x content-w) 96) (+ top-y 18)
                    (str (inc page) " / " total-pages) (:muted pal) :mono 22]
                   [:fill content-x (+ top-y hdr-h -2) content-w 1 (:rule pal)]]
             :hits []}
        blk-regs (mapv (fn [b]
                         (let [by (+ body-y (:rel-y b))
                               bh (:height b)
                               k (:kind b)
                               band-strokes (filterv (fn [s]
                                                       (let [[_ sy _ sh] (:bbox s)]
                                                         (and (< sy (+ by bh)) (> (+ sy sh) by))))
                                                     page-strokes)]
                           (case k
                             :heading
                             {:id [:blk doc-key (:id b)] :x content-x :y by :w content-w :h bh
                              :bg (:paper pal) :anchor (:anchor b)
                              :ops (cond-> [[:text content-x (+ by (:pad-top b)) (:title b) (:ink pal) :serif-bold (:px b)]]
                                     (seq band-strokes) (conj [:strokes band-strokes]))
                              :hits (if (:todo b) [{:x content-x :y by :w content-w :h bh :action [:toggle-todo (:id b)]}] [])}

                             :check
                             {:id [:blk doc-key (:id b)] :x content-x :y by :w content-w :h bh
                              :bg (:paper pal) :anchor (:anchor b)
                              :ops (cond-> [[:text (+ content-x 10) (+ by 4) (if (:checked? b) "×" "•")
                                             (if (:checked? b) (:done pal) (:ink pal)) :mono-bold 28]]
                                     true (into (map-indexed (fn [i l] [:text (+ content-x (:indent b)) (+ by (* i (:lh b))) l
                                                                        (if (:checked? b) (:muted pal) (:ink pal)) :serif (:px b)])
                                                             (:lines b)))
                                     (seq band-strokes) (conj [:strokes band-strokes]))
                              :hits [{:x content-x :y by :w content-w :h bh :action [:toggle-check (:id b)]}]}

                             :code
                             (let [{:keys [head-h code-h res-h code-lines res-lines result clh cpx]} b
                                   card-h (+ head-h code-h res-h)
                                   run-w 108
                                   run-x (- (+ content-x content-w) run-w 12)]
                               {:id [:blk doc-key (:id b)] :x content-x :y by :w content-w :h bh
                                :bg (:paper pal) :anchor (:anchor b)
                                :ops (cond-> [[:round-rect content-x by content-w card-h 10 (:surface pal) (:rule pal) 1]
                                              [:text (+ content-x 16) (+ by 12) (str "enchant" (when result (str " · " (:ms result) "ms"))) (:muted pal) :mono 19]
                                              [:round-rect run-x (+ by 6) run-w 32 8 (:accent-soft pal) (:accent pal) 1]
                                              (centered-text run-x (+ by 6) run-w 32 "Run >" (:accent pal) :sans-bold 19)]
                                       true (into (map-indexed (fn [i l] [:text (+ content-x 18) (+ by head-h 10 (* i clh)) l (:ink pal) :mono cpx]) code-lines))
                                       (seq res-lines) (into (map-indexed (fn [i l] [:text (+ content-x 18) (+ by head-h code-h 10 (* i 26)) l (:accent pal) :mono 20]) res-lines))
                                       (seq band-strokes) (conj [:strokes band-strokes]))
                                :hits [{:x (- run-x 14) :y by :w (+ run-w 24) :h (+ head-h 10) :action [:run-cell (:id b)]}]})

                             :canvas
                             {:id [:blk doc-key (:id b)] :x content-x :y by :w content-w :h bh
                              :bg (:paper pal) :anchor (:anchor b)
                              :ops (cond-> [[:lined-paper content-x (+ by 16) content-w (- bh 24) 48 (:line pal)]]
                                     (seq band-strokes) (conj [:strokes band-strokes]))
                              :hits []}

                             {:id [:blk doc-key (:id b)] :x content-x :y by :w content-w :h bh
                              :bg (:paper pal) :anchor (:anchor b)
                              :ops (cond-> (vec (map-indexed (fn [i l] [:text content-x (+ by (* i (or (:lh b) 34))) l (:ink-soft pal) :serif (or (:px b) 26)])
                                                             (or (:lines b) [(or (:text b) "")])))
                                     (seq band-strokes) (conj [:strokes band-strokes]))
                              :hits []})))
                       blocks)]
    {:regions (into [hdr] blk-regs) :total-pages total-pages}))

;; ── Pure Freehand Paper Sheet ────────────────────────────────────────────

(defn- scratch-scene-parts [st ink-h pal m]
  (let [{:keys [content-x content-w top-y body-y body-h]} m
        strokes (if ink-h (ink/strokes-for ink-h "scratch" 0) [])
        template (or (:sheet-template st) :dots)
        clear-w 92
        clear-x (- (+ content-x content-w) clear-w)
        tpl-x (- clear-x 112)
        hdr {:id [:scratch-hdr template (count strokes)]
             :x content-x :y top-y :w content-w :h 64 :bg (:paper pal)
             :ops [[:text content-x (+ top-y 4) "Paper Sheet" (:ink pal) :serif-bold 38]
                   [:round-rect tpl-x (+ top-y 8) 98 42 10 (:surface pal) (:rule pal) 1]
                   (centered-text tpl-x (+ top-y 8) 98 42 (if (= template :dots) "Lined" "Dots") (:ink pal) :sans 20)
                   [:round-rect clear-x (+ top-y 8) clear-w 42 10 (:surface pal) (:rule pal) 1]
                   (centered-text clear-x (+ top-y 8) clear-w 42 "Clear" (:muted pal) :sans 20)
                   [:fill content-x (+ top-y 62) content-w 1 (:rule-soft pal)]]
             :hits [{:x tpl-x :y top-y :w 98 :h 64 :action [:toggle-template]}
                    {:x clear-x :y top-y :w clear-w :h 64 :action [:clear-scratch]}]}
        canvas {:id [:scratch-canvas template (count strokes)]
                :x content-x :y (- body-y 16) :w content-w :h (+ body-h 16) :bg (:paper pal)
                :anchor "scratch:sheet"
                :ops (cond-> [(if (= template :dots)
                                [:dot-grid content-x (- body-y 16) content-w (+ body-h 16) 36 1.6 (:dot pal)]
                                [:lined-paper content-x (- body-y 16) content-w (+ body-h 16) 52 (:line pal)])]
                       (seq strokes) (conj [:strokes strokes]))
                :hits []}]
    {:regions [hdr canvas] :total-pages 1}))

;; ── Complete Pure-Data Scene Assembly ────────────────────────────────────

(defn scene
  "Build the decluttered xochitl-style pure-data scene for Enchant Paper."
  [st store-h ink-h]
  (let [pal (eink/palette (:color? st))
        m (metrics (:w st) (:h st) (get st :rail-open? true))
        {:keys [regions tame-count tame-items]}
        (case (:view st)
          :bujo     (bujo-scene-parts st store-h ink-h pal m)
          :library  (library-scene-parts st ink-h pal m)
          :notebook (notebook-scene-parts (:doc st) st ink-h pal m)
          :scratch  (scratch-scene-parts st ink-h pal m)
          (bujo-scene-parts st store-h ink-h pal m))
        tame-n (or tame-count (count (:tame-pressure (store/live-deductions store-h))))
        tame-xs (or tame-items (:tame-pressure (store/live-deductions store-h)))
        rail (rail-regions st pal m tame-n)
        drawer (when (:tame-open? st) (tame-drawer-region tame-xs pal m))
        ocr-pill (ocr-pill-region st pal m)]
    (cond-> (into (vec rail) regions)
      drawer   (conj drawer)
      ocr-pill (conj ocr-pill))))

(defn hit-test [sc x y]
  ;; Test top-most overlays (drawer, OCR pill) first by iterating in reverse!
  (first
    (for [r (reverse sc)
          h (:hits r)
          :when (inside? h x y)]
      (:action h))))

(defn anchor-at [sc _x y]
  (or (some (fn [r]
              (when (and (:anchor r) (>= y (:y r)) (< y (+ (:y r) (:h r))))
                (:anchor r)))
            sc)
      "margin"))
