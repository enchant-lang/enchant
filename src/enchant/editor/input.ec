;; Portable source editing. live.edit.model owns text splicing and document lines.
;; Each surface measures visual rows once for caret placement, selection and hit testing.
(ns ^:native enchant.editor.input
  (:require [clojure.string :as str]
            [enchant.editor.org :as org]
            [ui.render.input :as km]
            [live.edit.model :as model]
            [ui.theme :as theme]
            [ui.design.styles :as look]
            [ui.components :as parts]
            [ui.design.systems :as systems]))

;; ── Lossless Line Splitting & Line Offset Indexing ──────────────────────────

(defn split-lines [text] (model/lines text))

(defn line-starts
  "Return vector of document char offsets where each logical line begins."
  [lines]
  (loop [i 0 off 0 out []]
    (if (>= i (count lines))
      out
      (recur (inc i) (+ off (count (nth lines i)) 1) (conj out off)))))

(defn clamp-offset [text pos]
  (max 0 (min (count (str (or text ""))) (int (or pos 0)))))

(defn offset->line-col
  "Convert linear char offset `pos` in `text` to `{:line L :col C}`."
  [text pos]
  (let [s   (str (or text ""))
        p   (clamp-offset s pos)
        pre (subs s 0 p)
        lns (split-lines pre)]
    {:line (max 0 (dec (count lns)))
     :col  (if (empty? lns) 0 (count (last lns)))}))

(defn line-col->offset
  "Convert `{:line L :col C}` back to linear char offset in `text`."
  [text line col]
  (let [s   (str (or text ""))
        lns (split-lines s)
        n   (count lns)
        l   (max 0 (min (dec n) (int line)))]
    (loop [i 0 off 0]
      (if (= i l)
        (+ off (max 0 (min (count (nth lns l)) (int col))))
        (recur (inc i) (+ off (count (nth lns i)) 1))))))

;; ── Selection Model (GPUI anchor / head / goal-x) ───────────────────────────

(defn normalize-sel
  "Coerce a raw integer cursor OR selection map into `{:anchor :head :goal-x :selecting?}`."
  [text sel-or-int]
  (let [n (count (str (or text "")))]
    (cond
      (map? sel-or-int)
      (let [a (max 0 (min n (int (or (:anchor sel-or-int) (:head sel-or-int) n))))
            h (max 0 (min n (int (or (:head sel-or-int) a))))]
        {:anchor a
         :head h
         :goal-x (:goal-x sel-or-int)
         :selecting? (boolean (:selecting? sel-or-int))})

      (number? sel-or-int)
      (let [p (max 0 (min n (int sel-or-int)))]
        {:anchor p :head p :goal-x nil :selecting? false})

      :else
      {:anchor n :head n :goal-x nil :selecting? false})))

(defn sel-range [sel]
  (let [a (:anchor sel)
        h (:head sel)]
    (if (<= a h) [a h] [h a])))

(defn has-selection? [sel]
  (not= (:anchor sel) (:head sel)))

(defn- cells [pixels extent]
  (let [size (max 0 extent)]
    (if (not= size 0) (quot pixels size) pixels)))

(defn- fixed-viewport
  "Visible logical rows for a fixed-cell editor. Rendering and pointer input
   use the same offsets even when the active line scrolls horizontally."
  [node ui cw lh]
  (let [[_ _ w h] (:inner node) k (:key node) value (str (:value node))
        lines (if (seq (:lines node)) (:lines node) (split-lines value)) starts (line-starts lines)
        focused? (= k (:focus ui))
        sel (normalize-sel value (or (get-in ui [:selections k]) (get-in ui [:cursors k])))
        {line :line col :col} (offset->line-col value (:head sel))
        [a b] (sel-range sel) height (max 1 (cells h lh))
        gutter (if (or (= :input (:kind node)) (get-in node [:attrs :region-mode])) 0 (inc (max 3 (count (str (count lines))))))
        width (max 1 (- (cells w cw) gutter))
        scroll (min (max 0 (- (count lines) height)) (max 0 (or (:scroll-y node) 0)))
        top (if (and focused? (get-in ui [:follow-caret? k] true))
              (max (- (inc line) height) (min scroll line)) scroll)]
    {:gutter gutter
     :rows (mapv (fn [i]
                   (let [s (nth lines i) active? (and focused? (= i line))
                         left (if active? (max 0 (- col (max 0 (- width 2)))) 0)
                         end (min (count s) (+ left width)) start (+ (nth starts i) left)
                         n (- end left) label (str (inc i))]
                     {:number (if (zero? gutter) "" (str (apply str (repeat (- gutter 1 (count label)) " ")) label))
                      :start start :text (subs s left end) :caret (when active? (- col left))
                      :selection (if focused? [(max 0 (min n (- a start))) (max 0 (min n (- b start)))] [0 0])}))
                 (range top (min (count lines) (+ top height))))}))

(defn cell-viewport [node ui cw lh]
  (if-let [flow (:field-layout node)]
    (let [k (:key node) focused? (= k (:focus ui))
          sel (normalize-sel (:value node) (or (get-in ui [:selections k]) (get-in ui [:cursors k])))
          [a b] (sel-range sel) head (:head sel)]
      {:gutter 0
       :rows (mapv (fn [{:keys [doc-start doc-end text wrapped?]}]
                     (let [col (fn [offset] (max 0 (min (count text) (- offset doc-start))))]
                       {:number "" :start doc-start :text text
                        :caret (when (and focused? (<= doc-start head)
                                         (if wrapped? (< head doc-end) (<= head doc-end))) (col head))
                        :selection (if focused? [(col a) (col b)] [0 0])}))
                   (:vrows flow))})
    (fixed-viewport node ui cw lh)))

(defn cell-offset [node ui cw lh x y]
  (let [[ix iy] (:inner node) {:keys [gutter rows]} (cell-viewport node ui cw lh)
        r (nth rows (min (dec (count rows)) (cells (max 0 (- y iy)) lh)))
        col (max 0 (- (cells (max 0 (- x ix)) cw) gutter))]
    (+ (:start r) (min col (count (:text r))))))

(defn selected-text [text sel]
  (let [[s e] (sel-range sel)
        src   (str (or text ""))]
    (if (< s e) (subs src s (min e (count src))) "")))

(defn collapse-sel [pos]
  {:anchor pos :head pos :goal-x nil :selecting? false})

;; ── Word & Line Boundary Classification ─────────────────────────────────────

(defn- word-char? [ch]
  (let [c (str ch)]
    (or (str/includes? "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_" c)
        (and (= (count c) 1) (>= (ec.data.bytes/at c 0) 128)))))

(defn- space-char? [ch]
  (or (= ch " ") (= ch "\t")))

(defn- char-class [ch]
  (cond
    (= ch "\n")      :newline
    (space-char? ch) :space
    (word-char? ch)  :word
    :else            :punct))

(defn prev-word-offset
  "GPUI/Zed word-backward boundary from `pos`."
  [text pos]
  (let [s (str (or text ""))
        p (clamp-offset s pos)]
    (if (zero? p)
      0
      (let [p1 (dec p)
            c0 (char-class (subs s p1 p))]
        (if (= c0 :newline)
          p1
          ;; Skip horizontal whitespace first, then contiguous run of same class
          (let [p2 (loop [i p]
                     (if (and (pos? i) (= (char-class (subs s (dec i) i)) :space))
                       (recur (dec i))
                       i))]
            (if (zero? p2)
              0
              (let [cls (char-class (subs s (dec p2) p2))]
                (if (= cls :newline)
                  (if (< p2 p) p2 (dec p2))
                  (loop [i p2]
                    (if (and (pos? i) (= (char-class (subs s (dec i) i)) cls))
                      (recur (dec i))
                      i)))))))))))

(defn next-word-offset
  "GPUI/Zed word-forward boundary from `pos`."
  [text pos]
  (let [s (str (or text ""))
        n (count s)
        p (clamp-offset s pos)]
    (if (>= p n)
      n
      (let [c0 (char-class (subs s p (inc p)))]
        (if (= c0 :newline)
          (inc p)
          (let [p1 (loop [i p]
                     (if (and (< i n) (= (char-class (subs s i (inc i))) c0))
                       (recur (inc i))
                       i))]
            (if (= c0 :space)
              (if (< p1 n)
                (let [c1 (char-class (subs s p1 (inc p1)))]
                  (if (= c1 :newline)
                    p1
                    (loop [i p1]
                      (if (and (< i n) (= (char-class (subs s i (inc i))) c1))
                        (recur (inc i))
                        i))))
                p1)
              p1)))))))

(defn word-range-at
  "Return `[start end]` of the word/token at offset `pos` (for double-click)."
  [text pos]
  (let [s (str (or text ""))
        n (count s)
        p (clamp-offset s pos)]
    (if (zero? n)
      [0 0]
      (let [idx (if (and (= p n) (pos? p)) (dec p) p)
            cls (char-class (subs s idx (inc idx)))]
        (if (= cls :newline)
          [idx (inc idx)]
          (let [st (loop [i idx]
                     (if (and (pos? i) (= (char-class (subs s (dec i) i)) cls))
                       (recur (dec i))
                       i))
                en (loop [i (inc idx)]
                     (if (and (< i n) (= (char-class (subs s i (inc i))) cls))
                       (recur (inc i))
                       i))]
            [st en]))))))

(defn line-range-at
  "Return `[start end]` of the logical line containing `pos` (for triple-click)."
  [text pos]
  (let [s (str (or text ""))
        n (count s)
        p (clamp-offset s pos)
        st (loop [i p]
             (if (and (pos? i) (not= (subs s (dec i) i) "\n"))
               (recur (dec i))
               i))
        en0 (loop [i p]
              (if (and (< i n) (not= (subs s i (inc i)) "\n"))
                (recur (inc i))
                i))
        en (if (< en0 n) (inc en0) en0)]
    [st en]))

;; ── GPUI `ShapedLine` (Cached Cumulative Glyph X-Offsets) ───────────────────

(defonce GLYPH-ADV-CACHE (atom {}))
(defonce FONT-METRIC-CACHE (atom {}))
(defonce SHAPED-CACHE (atom {}))

(defn- glyph-advance [fk px ch]
  (let [k [fk px ch]
        v (get @GLYPH-ADV-CACHE k)]
    (if (some? v)
      v
      (let [w (:w (try (ec.gfx/measure-text ch fk px)
                       (catch _ {:w (max 6 (quot (* px 55) 100))})))]
        (when (> (count @GLYPH-ADV-CACHE) 4096)
          (reset! GLYPH-ADV-CACHE {}))
        (swap! GLYPH-ADV-CACHE assoc k w)
        w))))

(defn font-metrics [fk px]
  (let [k [fk px]
        v (get @FONT-METRIC-CACHE k)]
    (if (some? v)
      v
      (let [m (try (ec.gfx/measure-text "Ag" fk px)
                   (catch _ {:h (+ px 4) :ascent (quot (* px 4) 5) :descent (quot px 5)}))]
        (swap! FONT-METRIC-CACHE assoc k m)
        m))))

(defn shape-line
  "Shape a single visual line into a GPUI-style `ShapedLine` with exact cumulative
   `:x-offsets` `[0, x1, ..., xN]` for O(1) `x-for-index` and O(log N) `closest-index-for-x`."
  [text fk px]
  (let [s (str (or text ""))
        k [fk px s]
        cached (get @SHAPED-CACHE k)]
    (if cached
      cached
      (let [n  (count s)
            fm (font-metrics fk px)
            xs (loop [i 0 acc-x 0 out [0]]
                 (if (>= i n)
                   out
                   (let [adv (glyph-advance fk px (subs s i (inc i)))
                         nx  (+ acc-x adv)]
                     (recur (inc i) nx (conj out nx)))))
            sh {:text s
                :font fk
                :px px
                :x-offsets xs
                :width (nth xs n)
                :height (or (:h fm) (+ px 4))
                :ascent (or (:ascent fm) px)
                :descent (or (:descent fm) 3)}]
        (when (> (count @SHAPED-CACHE) 1024)
          (reset! SHAPED-CACHE {}))
        (swap! SHAPED-CACHE assoc k sh)
        sh))))

(defn x-for-index
  "GPUI `ShapedLine::x_for_index`: exact pixel X coordinate for char `col`."
  [shaped col]
  (let [xs (:x-offsets shaped)
        n  (dec (count xs))
        c  (max 0 (min n (int (or col 0))))]
    (nth xs c)))

(defn closest-index-for-x
  "GPUI `ShapedLine::closest_index_for_x`: binary search for nearest char boundary to `target-x`."
  [shaped target-x]
  (let [xs (:x-offsets shaped)
        n  (dec (count xs))
        tx (int (or target-x 0))]
    (cond
      (or (<= tx 0) (<= n 0)) 0
      (>= tx (nth xs n)) n
      :else
      (loop [lo 0 hi n]
        (if (<= (- hi lo) 1)
          (let [x0 (nth xs lo)
                x1 (nth xs hi)]
            (if (< (- tx x0) (- x1 tx)) lo hi))
          (let [mid (quot (+ lo hi) 2)]
            (if (<= (nth xs mid) tx)
              (recur mid hi)
              (recur lo mid))))))))

;; ── Org-Modern Mixed-Pitch Line Classifier ──────────────────────────────────

(defn classify-org-lines [lines]
  (mapv (fn [r] {:role (:role r) :level (or (:level r) 0)}) (org/rows lines)))

(defn- line-style [kind scale system fonts]
  (let [look (look/resolved kind #{} (:skin system))
        [font px lh] (get fonts (:type look) (:body fonts))]
    {:font font :px (theme/scale-px px scale) :lh (theme/scale-px lh scale)
     :ink (:ink look) :surface (:surface look) :line-l (:line-l look)
     :code-bg? (some? (:surface look)) :qbar? (some? (:line-l look))}))

(defn org-line-style [cls scale]
  (line-style (parts/source-line-kind cls) scale (systems/by-id :loom) (theme/font-specs :loom)))

;; ── Soft-Wrapping & Unified `DocLayout` ─────────────────────────────────────

(defn- wrap-line-ranges
  "Split `line` into visual `[start-col end-col]` slices fitting within `max-w` px.
   Prefers breaking after spaces; falls back to hard char break for long tokens."
  [line full max-w]
  (let [n (count line)]
    (if (or (zero? n) (<= max-w 0) (<= (:width full) max-w))
      [[0 n]]
      (let [xs (:x-offsets full)]
        (loop [start 0 out []]
          (if (>= start n)
            (if (empty? out) [[0 0]] out)
            (let [x0 (nth xs start)
                  ;; Advance to furthest char that fits within max-w
                  lim (loop [i (inc start)]
                        (cond
                          (> i n) n
                          (> (- (nth xs i) x0) max-w) (max (inc start) (dec i))
                          :else (recur (inc i))))]
              (if (>= lim n)
                (conj out [start n])
                ;; Prefer breaking cleanly right after the last space in (start..lim]
                (let [brk (loop [j lim]
                            (cond
                              (<= j start) lim
                              (= (subs line (dec j) j) " ") j
                              :else (recur (dec j))))]
                  (recur brk (conj out [start brk])))))))))))

(defn build-doc-layout
  "Build a complete GPUI-style `DocLayout` for `text` at `text-w` pixels and HiDPI `sc`.
   Supports soft-wrapping + mixed-pitch `:org` mode (or uniform `:mono`/`:sans`)."
  [text {:keys [text-w scale syntax wrap? theme-id text-style cell-width measure-text]}]
  (let [sc       (max 1.0 (double (or scale 1.0)))
        s        (str (or text ""))
        lines    (split-lines s)
        starts   (line-starts lines)
        org?     (= syntax :org)
        wrap-on? (not= wrap? false)
        classes  (when org? (classify-org-lines lines))
        tw       (max 1 (int (or text-w 400)))
        qpad     (theme/scale-px 6 sc)
        system (systems/by-id theme-id)
        fonts (theme/font-specs theme-id)
        kinds (if org? (mapv parts/source-line-kind classes) [])
        styles (when-not text-style
                 (into {} (for [kind (conj (set kinds) :code)] [kind (line-style kind sc system fonts)])))
        shape (cond
                cell-width (fn [line _ _]
                             (let [width (* (count line) cell-width)]
                               {:width width :x-offsets (vec (range 0 (+ width cell-width) cell-width))}))
                measure-text (fn [line _ px]
                               (let [xs (vec (reductions + 0 (map #(measure-text (str %) px) line)))]
                                 {:width (last xs) :x-offsets xs :height px}))
                :else shape-line)]
    (loop [li 0 y 0 vrows []]
      (if (>= li (count lines))
        {:text s
         :lines lines
         :line-starts starts
         :vrows vrows
         :total-h y
         :text-w tw
         :scale sc
         :syntax syntax}
        (let [ln     (nth lines li)
              d0     (nth starts li)
              cls    (when org? (nth classes li))
              st     (or text-style (get styles (if org? (nth kinds li) :code)))
              fk     (:font st)
              px     (:px st)
              lh     (:lh st)
              xpad   (if (:qbar? st) qpad 0)
              avail  (max 1 (- tw xpad))
              ranges (if (and wrap-on? (not (:code-bg? st)))
                       (wrap-line-ranges ln (shape ln fk px) avail)
                       [[0 (count ln)]])
              nr     (count ranges)]
          (let [res (loop [ri 0 cy y acc vrows]
                      (if (>= ri nr)
                        [cy acc]
                        (let [[c0 c1] (nth ranges ri)
                              sub     (subs ln c0 c1)
                              sh      (shape sub fk px)
                              vrow    {:vrow      (count acc)
                                       :line      li
                                       :first-v?  (zero? ri)
                                       :wrapped?  (< (inc ri) nr)
                                       :start-col c0
                                       :end-col   c1
                                       :doc-start (+ d0 c0)
                                       :doc-end   (+ d0 c1)
                                       :text      sub
                                       :shaped    sh
                                       :role      (or (:role cls) :body)
                                       :font      fk
                                       :px        px
                                       :ink       (:ink st)
                                       :surface   (:surface st)
                                       :line-l    (:line-l st)
                                       :code-bg?  (:code-bg? st)
                                       :qbar?     (:qbar? st)
                                       :x-pad     xpad
                                       :y         cy
                                       :h         lh}]
                          (recur (inc ri) (+ cy lh) (conj acc vrow)))))]
            (recur (inc li) (nth res 0) (nth res 1))))))))

(defn point-for-offset
  "Map a buffer char `offset` onto its exact visual row & local `(x, y, h)` in `doc-layout`."
  [doc-layout offset]
  (let [vrows (:vrows doc-layout)
        nv    (count vrows)
        off   (clamp-offset (:text doc-layout) offset)]
    (if (zero? nv)
      {:vrow 0 :line 0 :col 0 :x 0 :y 0 :h 20}
      (let [vr (loop [i 0]
                 (if (>= i (dec nv))
                   (nth vrows (dec nv))
                   (let [r (nth vrows i)]
                     (if (and (>= off (:doc-start r))
                              (if (:wrapped? r)
                                (< off (:doc-end r))
                                (<= off (:doc-end r))))
                       r
                       (recur (inc i))))))
            local-col (max 0 (- off (:doc-start vr)))
            x         (+ (:x-pad vr) (x-for-index (:shaped vr) local-col))]
        {:vrow (:vrow vr)
         :line (:line vr)
         :col  (+ (:start-col vr) local-col)
         :local-col local-col
         :x    x
         :y    (:y vr)
         :h    (:h vr)
         :row  vr}))))

(defn offset-for-point
  "Map document-local `(local-x, local-y)` pixels to the exact buffer char offset."
  [doc-layout local-x local-y]
  (let [vrows (:vrows doc-layout)
        nv    (count vrows)]
    (if (zero? nv)
      0
      (let [ly (max 0 (int local-y))
            vr (loop [i 0]
                 (if (>= i (dec nv))
                   (nth vrows (dec nv))
                   (let [r (nth vrows i)]
                     (if (< ly (+ (:y r) (:h r)))
                       r
                       (recur (inc i))))))
            rel-x (max 0 (- (int local-x) (:x-pad vr)))
            lcol  (closest-index-for-x (:shaped vr) rel-x)
            ;; Avoid landing at doc-end of a soft-wrapped row unless at end of line
            lcol' (if (and (:wrapped? vr) (= lcol (count (:text vr))) (pos? lcol))
                    (dec lcol)
                    lcol)]
        (+ (:doc-start vr) lcol')))))

(defn ensure-caret-visible
  "Compute pixel scroll offset `scroll-y` keeping caret `(cy, ch)` smoothly in view."
  [scroll-y caret-y caret-h view-h total-h]
  (let [vh    (max 1 (int view-h))
        max-s (max 0 (- (int total-h) vh))
        s0    (max 0 (min max-s (int (or scroll-y 0))))]
    (cond
      (< caret-y s0) (max 0 caret-y)
      (> (+ caret-y caret-h) (+ s0 vh)) (min max-s (max 0 (- (+ caret-y caret-h) vh)))
      :else s0)))

(defn selection-rects
  "Compute visible pixel highlight rects `[{:x :y :w :h}]` for active selection `sel`."
  [doc-layout sel]
  (if-not (has-selection? sel)
    []
    (let [[s e] (sel-range sel)
          vrows (:vrows doc-layout)
          pad-nl 6]
      (reduce (fn [acc vr]
                (let [d0 (:doc-start vr)
                      d1 (:doc-end vr)]
                  (if (or (<= e d0) (> s d1) (and (= s d1) (not (< d1 e))))
                    acc
                    (let [c0 (max 0 (- s d0))
                          c1 (min (count (:text vr)) (- e d0))
                          x0 (+ (:x-pad vr) (x-for-index (:shaped vr) c0))
                          x1 (+ (:x-pad vr) (x-for-index (:shaped vr) c1))
                          ;; Highlight trailing newline width when selection spans past this line
                          extra (if (and (not (:wrapped? vr)) (> e d1)) pad-nl 0)
                          rw (max (if (> extra 0) pad-nl 0) (+ (- x1 x0) extra))]
                      (if (pos? rw)
                        (conj acc {:x x0 :y (:y vr) :w rw :h (:h vr)})
                        acc)))))
              []
              vrows))))

;; ── Atomic Range Replacement, System Clipboard & Coalesced Transactions ─────

(defonce CLIPBOARD (atom ""))
(defonce SYNC-OS-CLIPBOARD (atom true))
(defonce TX-HISTORY (atom {}))

(def ^:private clip-tmp-path "/tmp/.enchant_ui_clipboard")

(defn clipboard-copy!
  "Copy `s` into the in-memory clipboard AND sync to Wayland system clipboard (`wl-copy`)
   non-blockingly when `WAYLAND_DISPLAY` is active."
  [s]
  (let [v (str (or s ""))]
    (reset! CLIPBOARD v)
    (when (and @SYNC-OS-CLIPBOARD (ec.sys/env "WAYLAND_DISPLAY"))
      (try
        (ec.io.fs/write clip-tmp-path v)
        (ec.sys/shell "sh" ["-c" (str "wl-copy < " clip-tmp-path " >/dev/null 2>&1 &")])
        (catch _ nil)))
    v))

(defn clipboard-paste
  "Read UTF-8/plain text from Wayland system clipboard (`wl-paste --no-newline`) when active,
   falling back cleanly to the in-memory clipboard."
  []
  (or (when (and @SYNC-OS-CLIPBOARD (ec.sys/env "WAYLAND_DISPLAY"))
        (or (try
              (let [r (ec.sys/cmd "wl-paste" ["--no-newline" "--type" "text/plain;charset=utf-8"])]
                (when (and (vector? r) (= (second r) 0) (string? (first r)) (not (empty? (first r))))
                  (reset! CLIPBOARD (first r))
                  (first r)))
              (catch _ nil))
            (try
              (let [r (ec.sys/cmd "wl-paste" ["--no-newline" "--type" "text/plain"])]
                (when (and (vector? r) (= (second r) 0) (string? (first r)) (not (empty? (first r))))
                  (reset! CLIPBOARD (first r))
                  (first r)))
              (catch _ nil))))
      @CLIPBOARD))

;; ── Coalesced Per-Editor Undo / Redo Transaction Stack (Zed/GPUI style) ─────

(defn record-tx!
  "Record a before/after edit transaction for editor key `k`, coalescing rapid typing
   within 600ms into a single undo unit while preserving exact `{:text :sel}`."
  ([k before-text before-sel after-text after-sel kind]
   (record-tx! TX-HISTORY k before-text before-sel after-text after-sel kind))
  ([history k before-text before-sel after-text after-sel kind]
   (when (and k (not= before-text after-text))
     (let [now (ec.lang.time/monotonic)]
       (swap! history
              (fn [m]
                (let [h    (or (get m k) {:undo [] :redo [] :last-ts 0 :last-kind nil})
                      u    (:undo h)
                      coal? (and (= kind :type)
                                 (= (:last-kind h) :type)
                                 (<= (- now (or (:last-ts h) 0)) 600)
                                 (seq u))
                      u'   (if coal?
                             u
                             (let [nu (conj u {:text before-text :sel before-sel})]
                               (if (> (count nu) 128) (subvec nu (- (count nu) 128)) nu)))]
                  (assoc m k {:undo u' :redo [] :last-ts now :last-kind kind}))))))
   true))

(defn- move-tx! [history k from to text sel]
  (let [taken (atom nil)]
    (swap! history
           (fn [m]
             (let [h (get m k) stack (get h from)]
               (reset! taken (last stack))
               (if (seq stack)
                 (assoc m k (assoc h from (subvec stack 0 (dec (count stack)))
                                   to (conj (or (get h to) []) {:text text :sel sel})
                                   :last-ts 0 :last-kind nil))
                 m))))
    (when-let [entry @taken]
      (let [sel (normalize-sel (:text entry) (:sel entry))]
        (assoc entry :sel sel :cursor (:head sel) :changed? true)))))

(defn undo-tx!
  ([k text sel] (undo-tx! TX-HISTORY k text sel))
  ([history k text sel] (move-tx! history k :undo :redo text sel)))

(defn redo-tx!
  ([k text sel] (redo-tx! TX-HISTORY k text sel))
  ([history k text sel] (move-tx! history k :redo :undo text sel)))

(defn clear-tx!
  ([k] (clear-tx! TX-HISTORY k))
  ([history k] (swap! history dissoc k)))

;; ── Bracket / Pair Matching & Auto-Closing (GPUI/Zed style) ─────────────────

(def ^:private open->close {"(" ")" "[" "]" "{" "}" "\"" "\""})
(def ^:private close->open {")" "(" "]" "[" "}" "{"})

(defn matching-bracket-offsets
  "If the caret at `pos` is adjacent to `(` `)` `[` `]` `{` `}`, return `[open-off close-off]`
   for GPUI-style matching bracket highlights (or `nil` if none)."
  [text pos]
  (let [s   (str (or text ""))
        n   (count s)
        p   (clamp-offset s pos)
        cand (cond
               (and (< p n) (or (contains? #{"(" "[" "{"} (subs s p (inc p)))
                                (contains? #{")" "]" "}"} (subs s p (inc p)))))
               p
               (and (pos? p) (or (contains? #{"(" "[" "{"} (subs s (dec p) p))
                                 (contains? #{")" "]" "}"} (subs s (dec p) p))))
               (dec p)
               :else nil)]
    (when (some? cand)
      (let [ch (subs s cand (inc cand))]
        (cond
          (contains? #{"(" "[" "{"} ch)
          (let [tgt (get open->close ch)]
            (loop [i (inc cand) depth 1]
              (cond
                (>= i n) nil
                (= (subs s i (inc i)) ch)  (recur (inc i) (inc depth))
                (= (subs s i (inc i)) tgt) (if (= depth 1) [cand i] (recur (inc i) (dec depth)))
                :else (recur (inc i) depth))))

          (contains? #{")" "]" "}"} ch)
          (let [tgt (get close->open ch)]
            (loop [i (dec cand) depth 1]
              (cond
                (< i 0) nil
                (= (subs s i (inc i)) ch)  (recur (dec i) (inc depth))
                (= (subs s i (inc i)) tgt) (if (= depth 1) [i cand] (recur (dec i) (dec depth)))
                :else (recur (dec i) depth))))

          :else nil)))))

(defn replace-range
  "Replace a half-open range of codepoints and collapse the selection after the replacement,
   returning `{:text new-text :sel collapsed-sel :changed? bool}`."
  [text start end replacement]
  (let [s   (str (or text ""))
        n   (count s)
        a   (max 0 (min n (int start)))
        b   (max a (min n (int end)))
        rep (str (or replacement ""))
        nt  (model/splice-text s a b rep)
        np  (+ a (count rep))]
    {:text nt
     :sel (collapse-sel np)
     :changed? (not= nt s)}))

(defn edit-text
  "Literal insertion and cursor movement for the original single-cursor interface."
  [text cursor ev multiline?]
  (let [s (str (or text ""))
        pos (clamp-offset s cursor)
        k (:key ev) ch (:ch ev) ctrl? (:ctrl? ev)
        move (fn [to] {:text s :cursor (clamp-offset s to) :changed? false})
        splice (fn [a b replacement]
                 (let [r (replace-range s a b replacement)]
                   {:text (:text r) :cursor (:head (:sel r)) :changed? true}))]
    (cond
      (and (= k :char) (string? ch) (not ctrl?)) (splice pos pos ch)
      (and (= k :enter) multiline?) (splice pos pos "\n")
      (= k :tab) (if multiline? (splice pos pos "  ") (move pos))
      (= k :backspace) (if (pos? pos) (splice (dec pos) pos "") (move pos))
      (= k :delete) (if (< pos (count s)) (splice pos (inc pos) "") (move pos))
      (= k :left) (move (dec pos))
      (= k :right) (move (inc pos))
      (and multiline? (contains? #{:up :down} k))
      (let [{:keys [line col]} (offset->line-col s pos)]
        (move (line-col->offset s (+ line (if (= k :up) -1 1)) col)))
      (or (= k :home) (and ctrl? (= ch "a")))
      (move (line-col->offset s (:line (offset->line-col s pos)) 0))
      (or (= k :end) (and ctrl? (= ch "e")))
      (move (line-col->offset s (:line (offset->line-col s pos)) (count s)))
      :else (move pos))))

(defn- leading-indent [line]
  (let [n (count line)]
    (loop [i 0]
      (if (and (< i n) (space-char? (subs line i (inc i))))
        (recur (inc i))
        (subs line 0 i)))))

(defn- selected-line-span
  "Return `[first-line last-line]` covered by selection `sel`."
  [text sel]
  (let [[ra rb] (sel-range sel)
        la (:line (offset->line-col text ra))
        lb0 (:line (offset->line-col text rb))
        ;; If selection ends exactly at col 0 of next line, exclude that trailing line
        cb (:col (offset->line-col text rb))
        lb (if (and (> rb ra) (zero? cb) (> lb0 la)) (dec lb0) lb0)]
    [la lb]))

(defn- indent-lines
  "Indent (`delta` > 0) or outdent (`delta` < 0) lines `[la..lb]` by 2 spaces."
  [text sel delta]
  (let [lines  (split-lines text)
        [la lb] (selected-line-span text sel)
        nlns   (loop [i 0 out []]
                 (if (>= i (count lines))
                   out
                   (let [ln (nth lines i)
                         ln' (if (and (>= i la) (<= i lb))
                               (if (pos? delta)
                                 (str "  " ln)
                                 (cond
                                   (str/starts-with? ln "  ") (subs ln 2)
                                   (str/starts-with? ln " ")  (subs ln 1)
                                   (str/starts-with? ln "\t") (subs ln 1)
                                   :else ln))
                               ln)]
                     (recur (inc i) (conj out ln')))))
        nt     (str/join "\n" nlns)
        na     (line-col->offset nt la 0)
        nb     (line-col->offset nt lb (count (nth nlns lb "")))]
    {:text nt
     :sel (if (= la lb)
            (collapse-sel (max na (min nb (+ (:head sel) (if (pos? delta) 2 -2)))))
            {:anchor na :head nb :goal-x nil :selecting? false})
     :changed? (not= nt text)}))

(defn- delete-current-line [text sel]
  (let [lines (split-lines text)
        n     (count lines)
        {:keys [line col]} (offset->line-col text (:head sel))]
    (if (<= n 1)
      {:text "" :sel (collapse-sel 0) :changed? (not (empty? text))}
      (let [nlns (vec (concat (subvec lines 0 line) (subvec lines (inc line))))
            nt   (str/join "\n" nlns)
            tln  (min line (dec (count nlns)))
            np   (line-col->offset nt tln col)]
        {:text nt :sel (collapse-sel np) :changed? true}))))

(defn- select-current-line [text sel]
  (let [[ra rb] (sel-range sel)
        n (count text)]
    (if (and (has-selection? sel) (< rb n))
      ;; Extend selection to include the next line (exact Zed/VSCode Ctrl-L behavior!)
      (let [[_ ne] (line-range-at text rb)]
        {:text text :sel {:anchor ra :head ne :goal-x nil :selecting? false} :changed? false})
      (let [[ls le] (line-range-at text (:head sel))]
        {:text text :sel {:anchor ls :head le :goal-x nil :selecting? false} :changed? false}))))

(defn- toggle-comment-lines [text sel syntax]
  (let [lines   (split-lines text)
        classes (when (= syntax :org) (classify-org-lines lines))
        [la lb] (selected-line-span text sel)
        prefix  (if (and classes (= :src (:role (nth classes la)))) ";; " "# ")
        plen    (count prefix)
        all-c?  (every? (fn [i] (str/starts-with? (str/triml (nth lines i)) (str/trim prefix)))
                        (range la (inc lb)))
        nlns    (loop [i 0 out []]
                  (if (>= i (count lines))
                    out
                    (let [ln (nth lines i)
                          ln' (if (and (>= i la) (<= i lb))
                                (let [ind (leading-indent ln)
                                      rst (subs ln (count ind))]
                                  (if all-c?
                                    (cond
                                      (str/starts-with? rst prefix) (str ind (subs rst plen))
                                      (str/starts-with? rst (str/trim prefix)) (str ind (subs rst (count (str/trim prefix))))
                                      :else ln)
                                    (str ind prefix rst)))
                                ln)]
                      (recur (inc i) (conj out ln')))))
        nt      (str/join "\n" nlns)
        np      (line-col->offset nt la (count (nth nlns la "")))]
    {:text nt :sel (collapse-sel np) :changed? (not= nt text)}))

(defn- smart-org-enter
  "Org-modern smart Enter: continues `- [ ] ` / `- ` list items when non-empty,
   clears empty list prefixes, and preserves indentation on code/indented lines."
  [s ra rb syntax]
  (let [{:keys [line col]} (offset->line-col s ra)
        lines  (split-lines s)
        cur-ln (nth lines line "")
        before (subs cur-ln 0 (min col (count cur-ln)))
        after  (subs cur-ln (min col (count cur-ln)))
        ind    (leading-indent before)
        tr-b   (subs before (count ind))
        org?   (= syntax :org)
        in-src? (and org? (= :src (:role (nth (classify-org-lines lines) line))))]
    (cond
      ;; Empty checkbox/bullet prefix -> clear the prefix cleanly!
      (and org? (not in-src?) (empty? (str/trim after))
           (or (= tr-b "- [ ] ") (= tr-b "- [ ]") (= tr-b "- ") (= tr-b "-")))
      (let [ls (line-col->offset s line 0)]
        (replace-range s ls rb ""))

      ;; Non-empty checkbox item at end -> continue with `- [ ] `
      (and org? (not in-src?)
           (or (str/starts-with? tr-b "- [ ] ")
               (str/starts-with? tr-b "- [X] ")
               (str/starts-with? tr-b "- [x] ")))
      (replace-range s ra rb (str "\n" ind "- [ ] "))

      ;; Non-empty bullet item -> continue with `- `
      (and org? (not in-src?) (str/starts-with? tr-b "- "))
      (replace-range s ra rb (str "\n" ind "- "))

      ;; Default: newline + preserve leading indentation
      :else
      (replace-range s ra rb (str "\n" ind)))))

;; ── Full GPUI Keyboard Editing Engine ───────────────────────────────────────

(defn- move-head [sel new-head shift? goal-x]
  (if shift?
    {:anchor (:anchor sel) :head new-head :goal-x goal-x :selecting? false}
    {:anchor new-head :head new-head :goal-x goal-x :selecting? false}))

(defn- move-vertical
  "Move caret up/down by `delta-rows` visual rows using cached `doc-layout` and preserved `goal-x`."
  [text sel doc-layout delta-rows shift?]
  (if (and doc-layout (seq (:vrows doc-layout)))
    (let [vrows (:vrows doc-layout)
          nv    (count vrows)
          pt    (point-for-offset doc-layout (:head sel))
          gx    (or (:goal-x sel) (:x pt))
          tvr   (max 0 (min (dec nv) (+ (:vrow pt) delta-rows)))
          row   (nth vrows tvr)
          rel-x (max 0 (- gx (:x-pad row)))
          lcol  (closest-index-for-x (:shaped row) rel-x)
          lcol' (if (and (:wrapped? row) (= lcol (count (:text row))) (pos? lcol))
                  (dec lcol)
                  lcol)
          nh    (+ (:doc-start row) lcol')]
      {:text text :sel (move-head sel nh shift? gx) :changed? false})
    ;; Fallback for TUI / headless without DocLayout
    (let [{:keys [line col]} (offset->line-col text (:head sel))
          gx  (or (:goal-x sel) col)
          nh  (line-col->offset text (+ line delta-rows) gx)]
      {:text text :sel (move-head sel nh shift? gx) :changed? false})))

(defn- move-line-vertically
  "Alt-Up / Alt-Down: swap the current logical line with the adjacent line."
  [text sel delta]
  (let [lines (split-lines text)
        n     (count lines)
        {:keys [line col]} (offset->line-col text (:head sel))
        tgt   (+ line delta)]
    (if (or (< tgt 0) (>= tgt n))
      {:text text :sel sel :changed? false}
      (let [a (nth lines line)
            b (nth lines tgt)
            nlns (-> lines (assoc line b) (assoc tgt a))
            nt   (str/join "\n" nlns)
            np   (line-col->offset nt tgt col)]
        {:text nt :sel (collapse-sel np) :changed? true}))))

(defn apply-edit
  "Apply a portable key event `ev` (`:key :ch :ctrl? :shift? :alt?`) to `text` + `sel`.
   Optionally uses `doc-layout` (GPUI `last_layout`) and `vis-rows` for visual-line
   Up/Down/PageUp/PageDown, Org-modern smart Enter, auto-close pairs, and multi-line indent.
   Returns `{:text s' :sel sel' :cursor head' :changed? bool :tx-kind kw}`."
  ([text sel-or-int ev multiline?]
   (apply-edit text sel-or-int ev multiline? nil 14))
  ([text sel-or-int ev multiline? doc-layout vis-rows]
   (let [s      (str (or text ""))
         n      (count s)
         sel    (normalize-sel s sel-or-int)
         [ra rb] (sel-range sel)
         has-s? (has-selection? sel)
         head   (:head sel)
         action (if (contains? ev :action) (:action ev)
                  (km/resolve-action [(if multiline? :editor :input)] (assoc ev :type :key)))
         k      (when-not action (:key ev))
         ch     (:ch ev)
         ctl?   (boolean (:ctrl? ev))
         shf?   (boolean (:shift? ev))
         alt?   (boolean (:alt? ev))
         syntax (when doc-layout (:syntax doc-layout))
         res
         (cond
           ;; ── Printable character insertion (with auto-closing pairs) ────
           (and (= k :char) (string? ch) (not ctl?) (not alt?))
           (let [closing (get open->close ch)
                 next-ch (when (< rb n) (subs s rb (inc rb)))]
             (cond
               ;; Wrap active selection in matching delimiters when typing `(`, `[`, `{`, `"`
               (and has-s? closing)
               (let [inner (subs s ra rb)
                     nt    (model/splice-text s ra rb (str ch inner closing))]
                 {:text nt
                  :sel {:anchor (inc ra) :head (inc rb) :goal-x nil :selecting? false}
                  :changed? true :tx-kind :edit})

               ;; Skip over matching closing delimiter when already immediately ahead
               (and (not has-s?) (contains? #{")" "]" "}" "\""} ch) (= next-ch ch))
               {:text s :sel (collapse-sel (inc head)) :changed? false}

               ;; Auto-close `(`, `[`, `{` when next char is EOF, space, newline, or closing bracket
               (and (not has-s?) (contains? #{"(" "[" "{"} ch)
                    (or (nil? next-ch) (contains? #{" " "\n" ")" "]" "}"} next-ch)))
               (let [nt (model/splice-text s ra rb (str ch closing))]
                 {:text nt :sel (collapse-sel (inc ra)) :changed? true :tx-kind :edit})

               :else
               (assoc (replace-range s ra rb ch)
                      :tx-kind (if (or (= ch " ") (= ch "\t")) :space :type))))

           ;; ── Enter (Org-modern smart list continuation + indent preserve) ─
           (and (= k :enter) multiline?)
           (assoc (smart-org-enter s ra rb syntax) :tx-kind :edit)

           ;; ── Tab / Shift-Tab (Multi-line Indent & Outdent) ──────────────
           (and (= k :tab) multiline?)
           (if has-s?
             (assoc (indent-lines s sel 1) :tx-kind :edit)
             (assoc (replace-range s ra rb "  ") :tx-kind :edit))

           (and (= action :editor/outdent) multiline?)
           (assoc (indent-lines s sel -1) :tx-kind :edit)

           ;; ── Backspace / Ctrl-Backspace / Ctrl-W (with pair backspace) ──
           (or (= k :backspace) (= action :editor/delete-word-backward))
           (cond
             has-s? (assoc (replace-range s ra rb "") :tx-kind :delete)
             (or ctl? alt? (= action :editor/delete-word-backward))
             (let [st (prev-word-offset s head)]
               (assoc (replace-range s st head "") :tx-kind :delete))
             ;; Pair-backspace: `(|)` -> delete both `(` and `)`
             (and (pos? head) (< head n)
                  (= (get open->close (subs s (dec head) head))
                     (subs s head (inc head))))
             (assoc (replace-range s (dec head) (inc head) "") :tx-kind :delete)
             (pos? head)
             (assoc (replace-range s (dec head) head "") :tx-kind :delete)
             :else {:text s :sel sel :changed? false})

           ;; ── Delete / Ctrl-Delete ───────────────────────────────────────
           (= k :delete)
           (cond
             has-s? (assoc (replace-range s ra rb "") :tx-kind :delete)
             (or ctl? alt?)
             (let [en (next-word-offset s head)]
               (assoc (replace-range s head en "") :tx-kind :delete))
             (< head n)
             (assoc (replace-range s head (inc head) "") :tx-kind :delete)
             :else {:text s :sel sel :changed? false})

           ;; ── GPUI / Zed Shortcuts (Ctrl-A/C/X/V/D/L/Shift-K/Slash) ─────
           (= action :editor/select-all)
           {:text s :sel {:anchor 0 :head n :goal-x nil :selecting? false} :changed? false}

           (and multiline? (= action :editor/select-line))
           (select-current-line s sel)

           (and multiline? (= action :editor/delete-line))
           (assoc (delete-current-line s sel) :tx-kind :delete)

           (and multiline? (= action :editor/toggle-comment))
           (assoc (toggle-comment-lines s sel syntax) :tx-kind :edit)

           (= action :editor/copy)
           (do (if has-s?
                 (clipboard-copy! (subs s ra rb))
                 (let [[ls le] (line-range-at s head)]
                   (clipboard-copy! (subs s ls le))))
               {:text s :sel sel :changed? false})

           (= action :editor/cut)
           (if has-s?
             (do (clipboard-copy! (subs s ra rb))
                 (assoc (replace-range s ra rb "") :tx-kind :delete))
             (let [[ls le] (line-range-at s head)]
               (clipboard-copy! (subs s ls le))
               (assoc (replace-range s ls le "") :tx-kind :delete)))

           (= action :editor/paste)
           (let [clip (clipboard-paste)]
             (if (empty? clip)
               {:text s :sel sel :changed? false}
               (let [ins (if multiline? clip (str/replace clip "\n" " "))]
                 (assoc (replace-range s ra rb ins) :tx-kind :paste))))

           (= action :editor/duplicate)
           (if has-s?
             (let [seg (subs s ra rb)]
               (assoc (replace-range s rb rb seg) :tx-kind :edit))
             (let [{:keys [line col]} (offset->line-col s head)
                   lns (split-lines s)
                   cur (nth lns line "")
                   nlns (vec (concat (subvec lns 0 (inc line)) [cur] (subvec lns (inc line))))
                   nt   (str/join "\n" nlns)
                   np   (line-col->offset nt (inc line) col)]
               {:text nt :sel (collapse-sel np) :changed? true :tx-kind :edit}))

           ;; ── Horizontal Motion (Left / Right + Ctrl/Alt word + Shift sel)
           (= k :left)
           (let [nh (cond
                      (and has-s? (not shf?) (not ctl?) (not alt?)) ra
                      (or ctl? alt?) (prev-word-offset s head)
                      :else (max 0 (dec head)))]
             {:text s :sel (move-head sel nh shf? nil) :changed? false})

           (= k :right)
           (let [nh (cond
                      (and has-s? (not shf?) (not ctl?) (not alt?)) rb
                      (or ctl? alt?) (next-word-offset s head)
                      :else (min n (inc head)))]
             {:text s :sel (move-head sel nh shf? nil) :changed? false})

           ;; ── Alt-Up / Alt-Down: Move Current Line ───────────────────────
           (and multiline? (= action :editor/move-line-up))
           (assoc (move-line-vertically s sel -1) :tx-kind :edit)

           (and multiline? (= action :editor/move-line-down))
           (assoc (move-line-vertically s sel 1) :tx-kind :edit)

           ;; ── Vertical Motion (Visual-Row Up / Down + PageUp / PageDown) ─
           (and (= k :up) multiline?)
           (move-vertical s sel doc-layout -1 shf?)

           (and (= k :down) multiline?)
           (move-vertical s sel doc-layout 1 shf?)

           (and (= k :pgup) multiline?)
           (move-vertical s sel doc-layout (- (max 3 (dec (or vis-rows 14)))) shf?)

           (and (= k :pgdn) multiline?)
           (move-vertical s sel doc-layout (max 3 (dec (or vis-rows 14))) shf?)

           ;; ── Home / End (+ Ctrl doc start/end + Smart Home) ─────────────
           (= k :home)
           (let [nh (if ctl?
                      0
                      (let [{:keys [line col]} (offset->line-col s head)
                            cur-ln (nth (split-lines s) line "")
                            ind-n  (count (leading-indent cur-ln))
                            target-col (if (and (pos? ind-n) (not= col ind-n)) ind-n 0)]
                        (line-col->offset s line target-col)))]
             {:text s :sel (move-head sel nh shf? nil) :changed? false})

           (or (= k :end) (and ctl? (= k :char) (= ch "e")))
           (let [nh (if (and ctl? (= k :end))
                      n
                      (let [{:keys [line]} (offset->line-col s head)
                            lns (split-lines s)
                            ln  (if (< line (count lns)) (nth lns line) "")]
                        (line-col->offset s line (count ln))))]
             {:text s :sel (move-head sel nh shf? nil) :changed? false})

           :else
           {:text s :sel sel :changed? false})]
     (assoc res :cursor (:head (:sel res))))))

;; ── GPUI Mouse Selection Primitives (Click, Drag, Double/Triple Click) ──────

(defn mouse-down
  "Handle mouse down at document-local `(local-x, local-y)` on `doc-layout`.
   `click-count`: 1 = place caret (or Shift-extend), 2 = select word, 3 = select line."
  [text sel-or-int doc-layout local-x local-y shift? click-count]
  (let [s   (str (or text ""))
        sel (normalize-sel s sel-or-int)
        off (offset-for-point doc-layout local-x local-y)]
    (cond
      (>= (or click-count 1) 3)
      (let [[a b] (line-range-at s off)]
        {:anchor a :head b :goal-x nil :selecting? false})

      (= (or click-count 1) 2)
      (let [[a b] (word-range-at s off)]
        {:anchor a :head b :goal-x nil :selecting? false})

      shift?
      {:anchor (:anchor sel) :head off :goal-x nil :selecting? true}

      :else
      {:anchor off :head off :goal-x nil :selecting? true})))

(defn mouse-drag
  "Extend active mouse selection while dragging across `doc-layout`."
  [text sel-or-int doc-layout local-x local-y]
  (let [s   (str (or text ""))
        sel (normalize-sel s sel-or-int)]
    (if-not (:selecting? sel)
      sel
      (let [off (offset-for-point doc-layout local-x local-y)]
        (assoc sel :head off :goal-x nil)))))

(defn mouse-up [sel-or-int text]
  (assoc (normalize-sel text sel-or-int) :selecting? false))
