;; Enchant Portable UI — Interactive Truecolor TUI Backend (`ec.ui.tui`).
;;
;; Renders the EXACT SAME Hiccup + `:look` + Loom Parts/Motifs tree via
;; `ec.ui.layout` (cell metrics) into a 2D cell grid with frame-to-frame ANSI
;; diffing, SGR mouse hit-testing, focus traversal, multiline text editing, and
;; live REPL socket polling (immediate repaint on every REPL eval!).
(ns ec.ui.tui
  (:require [clojure.string :as str]
            [ec.ui.editor :as ed]
            [ec.ui.keymap :as km]
            [ec.ui.layout :as layout]
            [ec.ui.live   :as live]
            [ec.ui.theme  :as theme]))

(def ^:private ESC "\u001b")

;; ── 2D Cell Buffer (vector of `rows` row-vectors of [ch fg bg bold? dim?]) ──

(defn make-grid [cols rows default-fg default-bg]
  (let [cell [" " default-fg default-bg false false]
        row  (vec (repeat cols cell))]
    (vec (repeat rows row))))

(defn- make-row-atoms [cols rows default-fg default-bg]
  (let [cell [" " default-fg default-bg false false]
        row  (vec (repeat cols cell))]
    (mapv (fn [_] (atom row)) (range rows))))

(defn- put-cell! [row-atoms cols rows x y ch fg bg bold? dim?]
  (when (and (>= x 0) (< x cols) (>= y 0) (< y rows))
    (let [ra     (nth row-atoms y)
          rv     @ra
          prev   (nth rv x)
          eff-bg (or bg (nth prev 2))
          eff-fg (or fg (nth prev 1))]
      (reset! ra (assoc rv x [ch eff-fg eff-bg bold? dim?])))))

(defn- fill-rect! [row-atoms cols rows [x y w h] [cx cy cw ch] bg]
  (when (and bg (pos? w) (pos? h))
    (let [x0 (max 0 (max x cx))
          y0 (max 0 (max y cy))
          x1 (min cols (min (+ x w) (+ cx cw)))
          y1 (min rows (min (+ y h) (+ cy ch)))]
      (when (and (< x0 x1) (< y0 y1))
        (let [span-w (- x1 x0)
              ;; Fast bulk row-slice replace (1 op per row instead of W per-cell swaps!)
              full-row? (and (zero? x0) (= x1 cols))
              blank-span (vec (repeat span-w [" " nil bg false false]))]
          (loop [py y0]
            (when (< py y1)
              (let [ra (nth row-atoms py)]
                (if full-row?
                  (reset! ra blank-span)
                  (let [rv @ra]
                    (reset! ra (into (into (subvec rv 0 x0) blank-span) (subvec rv x1))))))
              (recur (inc py)))))))))

(defn- draw-border! [row-atoms cols rows [x y w h] [cx cy cw ch] fg bg rounded?]
  (when (and fg (>= w 2) (>= h 2))
    (let [tl (if rounded? "╭" "┌")
          tr (if rounded? "╮" "┐")
          bl (if rounded? "╰" "└")
          br (if rounded? "╯" "┘")
          hz "─"
          vt "│"
          cx1 (+ cx cw)
          cy1 (+ cy ch)
          x2 (+ x w -1)
          y2 (+ y h -1)
          paint-h-row! (fn [py left-ch right-ch]
                         (when (and (>= py 0) (< py rows) (>= py cy) (< py cy1))
                           (let [ra (nth row-atoms py)
                                 rv @ra
                                 sx0 (max 0 (max x cx))
                                 sx1 (min cols (min (inc x2) cx1))]
                             (when (< sx0 sx1)
                               (reset! ra
                                       (loop [px sx0 acc rv]
                                         (if (>= px sx1)
                                           acc
                                           (let [ch (cond (= px x) left-ch (= px x2) right-ch :else hz)
                                                 prev (nth acc px)
                                                 ebg (or bg (nth prev 2))]
                                             (recur (inc px) (assoc acc px [ch fg ebg false false]))))))))))]
      (paint-h-row! y tl tr)
      (paint-h-row! y2 bl br)
      (let [vy0 (max 0 (max (inc y) cy))
            vy1 (min rows (min y2 cy1))
            left-ok?  (and (>= x 0) (< x cols) (>= x cx) (< x cx1))
            right-ok? (and (>= x2 0) (< x2 cols) (>= x2 cx) (< x2 cx1))]
        (when (or left-ok? right-ok?)
          (loop [py vy0]
            (when (< py vy1)
              (let [ra (nth row-atoms py)
                    rv @ra
                    rv1 (if left-ok?
                          (let [prev (nth rv x)]
                            (assoc rv x [vt fg (or bg (nth prev 2)) false false]))
                          rv)
                    rv2 (if right-ok?
                          (let [prev (nth rv1 x2)]
                            (assoc rv1 x2 [vt fg (or bg (nth prev 2)) false false]))
                          rv1)]
                (reset! ra rv2))
              (recur (inc py)))))))))

(defn- draw-text-line! [row-atoms cols rows x y s [cx cy cw ch] fg bg bold? dim?]
  (when (and (>= y cy) (< y (+ cy ch)) (>= y 0) (< y rows))
    (let [src   (str (or s ""))
          n     (count src)
          min-x (max 0 cx)
          max-x (min cols (+ cx cw))
          i0    (max 0 (- min-x x))
          i1    (min n (- max-x x))]
      (when (< i0 i1)
        (let [ra (nth row-atoms y)
              rv @ra]
          (reset! ra
                  (loop [i i0 acc rv]
                    (if (>= i i1)
                      acc
                      (let [px   (+ x i)
                            prev (nth acc px)
                            efg  (or fg (nth prev 1))
                            ebg  (or bg (nth prev 2))]
                        (recur (inc i)
                               (assoc acc px [(subs src i (inc i)) efg ebg bold? dim?])))))))))))

(defn paint-nodes
  "Paint laid-out nodes from `ec.ui.layout/layout-tree` into a 2D row-major cell grid."
  [nodes cols rows th ui-state]
  (let [base-bg (get-in th [:surfaces :base])
        base-fg (get-in th [:inks :text])
        focus-k (:focus ui-state)
        hover-k (:hover ui-state)
        cursors (or (:cursors ui-state) {})
        grid-t  (make-row-atoms cols rows base-fg base-bg)]
    (doseq [nd nodes]
      (let [kind     (:kind nd)
            ir       (:ir nd)
            k        (:key nd)
            focused? (and (some? k) (= k focus-k))
            hovered? (and (some? k) (= k hover-k))
            c        (theme/resolve-node-colors th ir focused? hovered?)
            rect     (:rect nd)
            inner    (:inner nd)
            clip     (:clip nd)
            iclip    (:inner-clip nd)
            [ix iy iw ih] inner]
        ;; Background fill
        (when (:bg c)
          (fill-rect! grid-t cols rows rect clip (:bg c)))
        ;; Border
        (when (and (pos? (:bw nd)) (:border c))
          (draw-border! grid-t cols rows rect clip (:border c) (:bg c) (> (:radius c) 2)))
        ;; Content by node kind
        (cond
          (= kind :hr)
          (let [[rx ry rw _] rect]
            (draw-text-line! grid-t cols rows rx ry
                             (apply str (repeat (max 0 rw) "─"))
                             clip (or (:border c) (get-in th [:lines :subtle])) (:bg c) false true))

          (= kind :progress)
          (let [attrs  (:attrs nd)
                v      (max 0 (or (:value attrs) 0))
                mx     (max 1 (or (:max attrs) 100))
                w-bar  (max 6 (or (:width attrs) 8))
                fill   (int (+ 0.5 (* (min 1.0 (/ (* 1.0 v) mx)) w-bar)))
                cap    (:caption attrs)
                ps     (theme/resolve-paint th (or (:tone attrs) :success) :soft)
                bar-s  (str "[" (apply str (repeat fill "█")) (apply str (repeat (max 0 (- w-bar fill)) "░")) "]"
                            (when cap (str " " cap)))]
            (draw-text-line! grid-t cols rows ix iy bar-s clip (:fg ps) (:bg ps) false false))

          (= kind :checkbox)
          (let [attrs (:attrs nd)
                chk?  (boolean (:checked? attrs))
                ps    (theme/resolve-paint th (if chk? :success :neutral) (if chk? :soft :plain))
                s     (str (if chk? "[x] " "[ ] ") (or (:text nd) ""))]
            (draw-text-line! grid-t cols rows ix iy s clip (:fg ps) (:bg ps) false false))

          (= kind :disclosure)
          (let [attrs (:attrs nd)
                s     (if (:open? attrs) " ▾ " " ▸ ")]
            (draw-text-line! grid-t cols rows ix iy s clip (:fg c) (:bg c) false false))

          (= kind :icon)
          (let [nm (or (:name (:attrs nd)) :dot)
                s  (case nm :check "✓" :chevron-down "▾" :chevron-right "▸" :play "▶" :plus "+" :close "×" "•")]
            (draw-text-line! grid-t cols rows ix iy s clip (:fg c) (:bg c) false false))

          (or (= kind :text) (= kind :leaf))
          (let [lines (or (:lines nd) [])]
            (loop [i 0]
              (when (< i (count lines))
                (draw-text-line! grid-t cols rows ix (+ iy i) (nth lines i)
                                 iclip (:fg c) (:bg c) (:bold? c) (:dim? c))
                (recur (inc i)))))

          (= kind :input)
          (let [val-s (str (or (:value nd) ""))
                ph    (str (or (:placeholder nd) ""))
                empty-v? (empty? val-s)
                shown (if (and empty-v? (not focused?)) ph val-s)
                fg    (if (and empty-v? (not focused?)) (get-in th [:inks :text-3]) (:fg c))
                sel   (when focused?
                        (ed/normalize-sel val-s (or (get-in ui-state [:selections k])
                                                    (get cursors k)
                                                    (count val-s))))
                cur   (if sel (:head sel) (layout/clamp-cursor val-s (or (get cursors k) (count val-s))))
                [s0 s1] (if (and sel (ed/sel-non-empty? sel)) (ed/sel-range sel) [0 0])
                hscroll (max 0 (- cur (max 0 (- iw 2))))
                vis   (if (< hscroll (count shown)) (subs shown hscroll) "")
                sel-bg (get-in th [:surfaces :selected])]
            (draw-text-line! grid-t cols rows ix iy vis iclip fg (:bg c) false empty-v?)
            (when (and focused? (> s1 s0))
              (loop [ci (max s0 hscroll)]
                (when (and (< ci s1) (< (- ci hscroll) iw))
                  (let [px (+ ix (- ci hscroll))
                        ch-at (if (< ci (count val-s)) (subs val-s ci (inc ci)) " ")]
                    (put-cell! grid-t cols rows px iy ch-at fg sel-bg false false))
                  (recur (inc ci)))))
            (when focused?
              (let [cx-pos (+ ix (- cur hscroll))
                    ch-at  (if (< cur (count val-s)) (subs val-s cur (inc cur)) " ")]
                (when (and (>= cx-pos ix) (< cx-pos (+ ix iw)))
                  (put-cell! grid-t cols rows cx-pos iy ch-at
                             (get-in th [:surfaces :base]) (get-in th [:lines :focus]) true false)))))

          (= kind :textarea)
          (let [val-s   (str (or (:value nd) ""))
                lines   (or (:lines nd) [""])
                sel     (when focused?
                          (ed/normalize-sel val-s (or (get-in ui-state [:selections k])
                                                      (get cursors k)
                                                      (count val-s))))
                cur     (if sel (:head sel) (layout/clamp-cursor val-s (or (get cursors k) (count val-s))))
                [s0 s1] (if (and sel (ed/sel-non-empty? sel)) (ed/sel-range sel) [0 0])
                sel-bg  (get-in th [:surfaces :selected])
                lc      (layout/cursor->line-col val-s cur)
                cur-ln  (:line lc)
                cur-col (:col lc)
                sy0     (or (:scroll-y nd) 0)
                ;; Keep cursor vertically visible
                sy      (cond
                          (< cur-ln sy0) cur-ln
                          (>= cur-ln (+ sy0 (max 1 ih))) (- cur-ln (max 1 ih) -1)
                          :else sy0)
                gutter-w 4
                text-x  (+ ix gutter-w)
                text-w  (max 1 (- iw gutter-w))
                line-starts (loop [i 0 off 0 acc []]
                              (if (>= i (count lines))
                                acc
                                (recur (inc i) (+ off (count (nth lines i)) 1) (conj acc off))))]
            (loop [row 0]
              (when (< row ih)
                (let [li (+ sy row)
                      py (+ iy row)]
                  (when (< li (count lines))
                    (let [lnum  (str (inc li))
                          pad-l (str (apply str (repeat (max 0 (- 3 (count lnum))) " ")) lnum " ")
                          ln-s  (nth lines li)
                          ln-off (nth line-starts li 0)
                          ln-end (+ ln-off (count ln-s))
                          hscr  (if (and focused? (= li cur-ln))
                                  (max 0 (- cur-col (max 0 (- text-w 2))))
                                  0)
                          vis   (if (< hscr (count ln-s)) (subs ln-s hscr) "")]
                      (draw-text-line! grid-t cols rows ix py pad-l iclip
                                       (if (and focused? (= li cur-ln))
                                         (get-in th [:inks :accent])
                                         (get-in th [:inks :text-3]))
                                       (:bg c) false true)
                      (draw-text-line! grid-t cols rows text-x py vis iclip
                                       (:fg c) (:bg c) false false)
                      ;; Selection highlight across characters on this line
                      (when (and focused? (> s1 s0) (< ln-off s1) (>= ln-end s0))
                        (let [ls0 (max 0 (- s0 ln-off))
                              ls1 (min (count ln-s) (- s1 ln-off))]
                          (loop [ci (max ls0 hscr)]
                            (when (and (< ci ls1) (< (- ci hscr) text-w))
                              (let [px (+ text-x (- ci hscr))
                                    ch-at (subs ln-s ci (inc ci))]
                                (put-cell! grid-t cols rows px py ch-at (:fg c) sel-bg false false))
                              (recur (inc ci))))))
                      (when (and focused? (= li cur-ln))
                        (let [cx-pos (+ text-x (- cur-col hscr))
                              ch-at  (if (< cur-col (count ln-s)) (subs ln-s cur-col (inc cur-col)) " ")]
                          (when (and (>= cx-pos text-x) (< cx-pos (+ text-x text-w)))
                            (put-cell! grid-t cols rows cx-pos py ch-at
                                       (get-in th [:surfaces :base]) (get-in th [:lines :focus]) true false))))))
                  (recur (inc row))))))

          :else nil)))
    (mapv deref grid-t)))

;; ── Frame-to-Frame ANSI Truecolor Diff Emitter ──────────────────────────────

(defn- cell-sgr [[_ fg bg bold? dim?]]
  (let [parts (cond-> ["0"]
                bold? (conj "1")
                dim?  (conj "2")
                fg    (conj (theme/rgb->ansi-fg fg))
                bg    (conj (theme/rgb->ansi-bg bg)))]
    (str ESC "[" (str/join ";" parts) "m")))

(defn diff-grids
  "Compute minimal ANSI escape string transforming `prev` row-major grid into `next`.
   Skips identical rows in O(1)!"
  [prev next cols rows]
  (let [full? (or (nil? prev) (not= (count prev) (count next)))
        out   (atom [])
        last-sgr (atom nil)
        last-pos (atom [-1 -1])]
    (loop [y 0]
      (when (< y rows)
        (let [nrow (nth next y)
              prow (when-not full? (nth prev y))]
          (when (or full? (not= nrow prow))
            (loop [x 0]
              (when (< x cols)
                (let [nc (nth nrow x)
                      pc (when-not full? (nth prow x))]
                  (when (or full? (not= nc pc))
                    (let [[lx ly] @last-pos]
                      (when (or (not= ly y) (not= lx x))
                        (swap! out conj (str ESC "[" (inc y) ";" (inc x) "H"))))
                    (let [sgr (cell-sgr nc)]
                      (when (not= sgr @last-sgr)
                        (swap! out conj sgr)
                        (reset! last-sgr sgr)))
                    (swap! out conj (nth nc 0))
                    (reset! last-pos [(inc x) y])))
                (recur (inc x))))))
        (recur (inc y))))
    (when (seq @out)
      (swap! out conj (str ESC "[0m")))
    (apply str @out)))

(defn grid->plain-text
  "Convert a 2D row-major cell grid into newline-separated plain text (great for headless tests)."
  [grid _cols rows]
  (str/join "\n"
            (mapv (fn [y]
                    (apply str (mapv (fn [cell] (nth cell 0)) (nth grid y))))
                  (range rows))))

(defn render-headless
  "Render `session` into a TUI cell grid & plain-text snapshot without touching stdout."
  [session cols rows]
  (let [hiccup (live/render-hiccup session :tui)
        ui     @(:ui session)
        th     (theme/get-theme @(:theme session))
        nodes  (layout/layout-tree hiccup cols rows layout/tui-metrics (:scrolls ui))
        grid   (paint-nodes nodes cols rows th ui)]
    {:nodes nodes
     :grid  grid
     :text  (grid->plain-text grid cols rows)
     :ansi  (diff-grids nil grid cols rows)}))

;; ── Raw-TTY Input Parser (Keys + Modifiers + SGR Mouse + Bracketed Paste) ───

(defn- parse-int-safe [s]
  (try (int (read-string s)) (catch _ 0)))

(defn- decode-xterm-mods [mod-num]
  (let [m (max 0 (dec (or mod-num 1)))]
    {:shift? (not= 0 (bit-and m 1))
     :alt?   (not= 0 (bit-and m 2))
     :ctrl?  (not= 0 (bit-and m 4))}))

(defn- char-byte-at [s idx]
  (ec.bytes/at (subs s idx (inc idx)) 0))

(defn parse-input-bytes
  "Parse raw terminal input bytes/string into a vector of portable input events:
   `{:type :key :key :char|:enter|:backspace|:tab|:shift-tab|:esc|:up|:down|:left|:right|:home|:end|:delete|:pgup|:pgdn :ch s :ctrl? bool :shift? bool :alt? bool}`
   or `{:type :mouse :action :down|:up|:move|:wheel-up|:wheel-down :x col :y row}`.
   Properly converts `#bytes<N>` from `ec.tty/read` into a UTF-8 string and
   handles xterm CSI modifiers (`1;2A`, `1;5C`, `1;3A`), SS3 (`ESC O H/F`),
   SGR mouse (`ESC [ < ...`), bracketed paste (`200~`/`201~`), focus events (`I`/`O`),
   and multi-byte UTF-8 characters."
  [raw]
  (let [s (str (or raw ""))
        n (count s)]
    (loop [i 0 out []]
      (if (>= i n)
        out
        (let [ch (subs s i (inc i))
              b  (ec.bytes/at ch 0)]
          (cond
            ;; Escape / CSI / SS3 / Alt-key sequence
            (= b 27)
            (cond
              (>= (inc i) n)
              (recur (inc i) (conj out {:type :key :key :esc}))

              ;; CSI: ESC [ ...
              (= (char-byte-at s (inc i)) 91)
              (let [j (+ i 2)]
                (cond
                  ;; SGR Mouse: ESC [ < btn ; col ; row M/m
                  (and (< j n) (= (char-byte-at s j) 60))
                  (let [end-i (loop [k (inc j)]
                                (if (>= k n)
                                  k
                                  (let [c (char-byte-at s k)]
                                    (if (or (= c 77) (= c 109)) k (recur (inc k))))))]
                    (if (< end-i n)
                      (let [body  (subs s (inc j) end-i)
                            parts (str/split body ";")
                            btn   (parse-int-safe (nth parts 0 "0"))
                            mx    (dec (parse-int-safe (nth parts 1 "1")))
                            my    (dec (parse-int-safe (nth parts 2 "1")))
                            down? (= (char-byte-at s end-i) 77)
                            act   (cond
                                    (= btn 64) :wheel-up
                                    (= btn 65) :wheel-down
                                    (>= btn 32) :move
                                    (and (= btn 0) down?) :down
                                    :else :up)]
                        (recur (inc end-i) (conj out {:type :mouse :action act :x mx :y my})))
                      (recur n out)))

                  ;; General CSI sequence: ESC [ <param bytes 0x30..0x3F>* <final byte 0x40..0x7E>
                  (< j n)
                  (let [end-i (loop [k j]
                                (if (>= k n)
                                  k
                                  (let [c (char-byte-at s k)]
                                    (if (and (>= c 64) (<= c 126))
                                      k
                                      (recur (inc k))))))]
                    (if (< end-i n)
                      (let [final-b (char-byte-at s end-i)
                            params  (subs s j end-i)
                            parts   (if (empty? params) [] (str/split params ";"))
                            p0      (if (seq parts) (parse-int-safe (nth parts 0 "0")) 0)
                            mods    (if (>= (count parts) 2)
                                      (decode-xterm-mods (parse-int-safe (nth parts 1 "1")))
                                      {})
                            mk-ev   (fn [kw] (merge {:type :key :key kw} mods))
                            ev      (case final-b
                                      65 (mk-ev :up)
                                      66 (mk-ev :down)
                                      67 (mk-ev :right)
                                      68 (mk-ev :left)
                                      72 (mk-ev :home)
                                      70 (mk-ev :end)
                                      90 {:type :key :key :shift-tab :shift? true}
                                      ;; Focus in/out (ESC [ I / ESC [ O) -> ignore silently
                                      73 nil
                                      79 nil
                                      ;; Tilde sequences (Delete/Home/End/PgUp/PgDn/Bracketed Paste)
                                      126 (case p0
                                            1   (mk-ev :home)
                                            3   (mk-ev :delete)
                                            4   (mk-ev :end)
                                            5   (mk-ev :pgup)
                                            6   (mk-ev :pgdn)
                                            7   (mk-ev :home)
                                            8   (mk-ev :end)
                                            200 nil ;; bracketed paste start
                                            201 nil ;; bracketed paste end
                                            nil)
                                      nil)]
                        (recur (inc end-i) (if ev (conj out ev) out)))
                      (recur n out)))

                  :else
                  (recur n (conj out {:type :key :key :esc}))))

              ;; SS3: ESC O A/B/C/D/H/F
              (and (= (char-byte-at s (inc i)) 79) (< (+ i 2) n))
              (let [c2 (char-byte-at s (+ i 2))
                    ev (case c2
                         65 {:type :key :key :up}
                         66 {:type :key :key :down}
                         67 {:type :key :key :right}
                         68 {:type :key :key :left}
                         72 {:type :key :key :home}
                         70 {:type :key :key :end}
                         nil)]
                (recur (+ i 3) (if ev (conj out ev) out)))

              ;; Alt + printable ASCII (e.g. ESC + f/b)
              (let [b2 (char-byte-at s (inc i))]
                (and (>= b2 32) (< b2 127)))
              (recur (+ i 2) (conj out {:type :key :key :char :ch (subs s (inc i) (+ i 2)) :alt? true}))

              :else
              (recur (inc i) (conj out {:type :key :key :esc})))

            ;; Enter / CR / LF
            (or (= b 13) (= b 10))
            (recur (inc i) (conj out {:type :key :key :enter}))

            ;; Tab
            (= b 9)
            (recur (inc i) (conj out {:type :key :key :tab}))

            ;; Backspace (DEL 127 or BS 8)
            (or (= b 127) (= b 8))
            (recur (inc i) (conj out {:type :key :key :backspace}))

            ;; Ctrl-A .. Ctrl-Z (1..26)
            (and (>= b 1) (<= b 26))
            (let [cch (subs "abcdefghijklmnopqrstuvwxyz" (dec b) b)]
              (recur (inc i) (conj out {:type :key :key :char :ch cch :ctrl? true})))

            ;; Printable ASCII / complete multi-byte UTF-8 char
            (>= b 32)
            (recur (inc i) (conj out {:type :key :key :char :ch ch :ctrl? false}))

            :else
            (recur (inc i) out)))))))

;; ── Portable Event Handling (shared logic with GUI!) ────────────────────────

(defn find-node-by-key [nodes k]
  (some (fn [nd] (when (= (:key nd) k) nd)) nodes))

(defonce ^:private EDIT-BURST-CACHE (atom nil))

(defn- resolve-node-text [session fk fnd]
  (let [ec @EDIT-BURST-CACHE]
    (if (and ec
             (= (:sid ec) (:id session))
             (= (:key ec) fk)
             (= (:rev ec) @(:rev session)))
      (:text ec)
      (str (or (:value fnd) "")))))

(defn handle-input-event!
  "Process one parsed key or mouse event against `session` and `nodes`.
   Returns `:quit` when user requests exit (Ctrl-C / Ctrl-Q), else `:ok`."
  [session nodes ev]
  (let [ui-atom (:ui session)]
    (cond
      (= (:type ev) :mouse)
      (let [act (:action ev)
            mx  (:x ev)
            my  (:y ev)]
        (cond
          (= act :down)
          (when-let [nd (layout/hit-test nodes mx my)]
            (let [k (:key nd)
                  kind (:kind nd)
                  attrs (:attrs nd)]
              (when k
                (swap! ui-atom assoc :focus k))
              (cond
                (= kind :textarea)
                (let [[ix iy _ _] (:inner nd)
                      sy (or (:scroll-y nd) 0)
                      ln (+ sy (max 0 (- my iy)))
                      col (max 0 (- mx ix 4))
                      pos (layout/line-col->cursor (:value nd) ln col)]
                  (swap! ui-atom
                         (fn [u]
                           (-> u
                               (assoc-in [:cursors k] pos)
                               (assoc-in [:selections k] (ed/collapse-sel pos))
                               (assoc-in [:follow-caret? k] true)))))

                (= kind :input)
                (let [[ix _ _ _] (:inner nd)
                      pos (layout/clamp-cursor (:value nd) (max 0 (- mx ix)))]
                  (swap! ui-atom
                         (fn [u]
                           (-> u
                               (assoc-in [:cursors k] pos)
                               (assoc-in [:selections k] (ed/collapse-sel pos))))))

                (:on-click attrs)
                (live/dispatch! session (:on-click attrs))

                :else nil)))

          (or (= act :wheel-up) (= act :wheel-down))
          (when-let [sn (layout/hit-scroll nodes mx my)]
            (let [k (:key sn)
                  d (if (= act :wheel-up) -3 3)]
              (swap! ui-atom update-in [:scrolls k] (fn [v] (max 0 (+ (or v 0) d))))))

          :else nil)
        :ok)

      (= (:type ev) :key)
      (let [k      (:key ev)
            ch     (:ch ev)
            ctl?   (:ctrl? ev)
            fk     (:focus @ui-atom)
            fnd    (when fk (find-node-by-key nodes fk))
            gui?   (or (= (:source ev) :gui)
                       (and (nil? (:source ev)) (= (:target @ui-atom) :gui)))
            ml?    (and fnd (= (:kind fnd) :textarea))
            in-ed? (and fnd (or ml? (= (:kind fnd) :input)))
            ctxs   (cond
                     (= fk :palette-input) [:palette :input :global]
                     ml?                   [:editor :global]
                     in-ed?                [:input :global]
                     :else                 [:global])
            action (km/resolve-action ctxs ev)
            apply-editor-tx!
            (fn [res val-s sel0 record?]
              (let [attrs (:attrs fnd)]
                (when (and record? (:changed? res))
                  (ed/record-tx! fk val-s sel0 (:text res) (:sel res) (or (:tx-kind res) :edit)))
                (swap! ui-atom
                       (fn [uu]
                         (-> uu
                             (assoc-in [:selections fk] (:sel res))
                             (assoc-in [:cursors fk] (:cursor res))
                             (assoc-in [:follow-caret? fk] true))))
                (when (and (:changed? res) (:on-input attrs))
                  (let [ev-spec (:on-input attrs)
                        ev-term (if (vector? ev-spec)
                                  (conj ev-spec (:text res))
                                  [ev-spec (:text res)])]
                    (live/dispatch! session ev-term)
                    (reset! EDIT-BURST-CACHE {:sid (:id session)
                                              :key fk
                                              :rev @(:rev session)
                                              :text (:text res)})))
                :ok))]
        (cond
          ;; Quit (Ctrl-Q always quits; Ctrl-C / Ctrl-D quit in TUI or outside text inputs so Ctrl-C copies & Ctrl-D duplicates in GUI!)
          (or (= action :app/quit)
              (and ctl? (or (= ch "c") (= ch "d")) (or (not gui?) (not in-ed?))))
          :quit

          ;; Global / Palette Keymap Actions (live-customizable via `ec.ui.keymap/bind!`!)
          (= action :palette/toggle)
          (do (live/dispatch! session [:palette/toggle])
              (swap! ui-atom assoc :focus :palette-input)
              :ok)

          (= action :palette/run-selected)
          (do (live/dispatch! session [:palette/run-selected])
              (swap! ui-atom assoc :focus :org-editor)
              :ok)

          (= action :palette/close)
          (do (live/dispatch! session [:palette/close]) :ok)

          (= action :focus/next)
          (do (swap! ui-atom assoc :focus (layout/next-focus nodes fk 1)) :ok)

          (= action :focus/prev)
          (do (swap! ui-atom assoc :focus (layout/next-focus nodes fk -1)) :ok)

          ;; Coalesced Per-Editor Undo / Redo (falls back to global history when stack empty!)
          (and ml? (or (= action :editor/undo) (= action :editor/redo)))
          (let [val-s (resolve-node-text session fk fnd)
                sel0  (ed/normalize-sel val-s (or (get-in @ui-atom [:selections fk])
                                                  (get-in @ui-atom [:cursors fk])
                                                  (count val-s)))
                tx    (if (= action :editor/undo)
                        (ed/undo-tx! fk val-s sel0)
                        (ed/redo-tx! fk val-s sel0))]
            (if tx
              (apply-editor-tx! tx val-s sel0 false)
              (do (live/dispatch! session [(if (= action :editor/undo) :history/undo :history/redo)])
                  :ok)))

          ;; Vector or global non-editor action from keymap (e.g. `[:palette/move -1]`, `:file/save`, `:theme/cycle`)
          (and (some? action)
               (or (vector? action)
                   (not (str/starts-with? (str action) ":editor/"))))
          (do (live/dispatch! session (if (vector? action) action [action])) :ok)

          ;; Tab cycles focus outside multiline editors
          (and (= k :tab) (not ml?))
          (do (swap! ui-atom assoc :focus (layout/next-focus nodes fk 1)) :ok)

          ;; Focused text input / textarea (powered by GPUI-inspired `ec.ui.editor`!)
          in-ed?
          (let [attrs (:attrs fnd)]
            (if (and (not ml?) (= k :enter) (:on-keydown.enter attrs))
              (do (live/dispatch! session (:on-keydown.enter attrs)) :ok)
              (let [val-s  (resolve-node-text session fk fnd)
                    u      @ui-atom
                    sel0   (ed/normalize-sel val-s (or (get-in u [:selections fk])
                                                       (get-in u [:cursors fk])
                                                       (count val-s)))
                    sf     (when-let [sa (:surface session)] @sa)
                    ecache (when-let [ca (:editor-cache sf)] (get @ca fk))
                    dlay   (when (and ml? ecache (= (:text (:layout ecache)) val-s))
                             (:layout ecache))
                    vrows  (or (:vis-rows ecache) 14)
                    res    (ed/apply-edit val-s sel0 ev ml? dlay vrows)]
                (apply-editor-tx! res val-s sel0 true))))

          ;; Focused button activated by Enter or Space
          (and fnd (or (= k :enter) (and (= k :char) (= ch " "))) (:on-click (:attrs fnd)))
          (do (live/dispatch! session (:on-click (:attrs fnd))) :ok)

          :else :ok))

      :else :ok)))

;; ── Interactive Raw-TTY Lifecycle (`attach!` + `run!`) ─────────────────────

(defn attach!
  "Attach an interactive raw-TTY surface to `session` (can run standalone via
   `tui/run!` or simultaneously alongside GUI + Web on one shared REPL port!).
   Returns a lifecycle handle `{:kind :tui :poll-fds :step! :repaint! :close!}`."
  [session _opts]
  (let [sz0      (ec.tty/size)
        cols-a   (atom (max 40 (or (:cols sz0) 80)))
        rows-a   (atom (max 16 (or (:rows sz0) 24)))
        prev-g   (atom nil)
        nodes-a  (atom [])
        last-rev (atom -1)
        closed?  (atom false)
        repaint! (fn [force?]
                   (when-not @closed?
                     (let [rev @(:rev session)]
                       (when (or force? (not= rev @last-rev))
                         (let [hiccup (live/render-hiccup session :tui)
                               ui     @(:ui session)
                               th     (theme/get-theme @(:theme session))
                               c      @cols-a
                               r      @rows-a
                               nodes  (layout/layout-tree hiccup c r layout/tui-metrics (:scrolls ui))
                               grid   (paint-nodes nodes c r th ui)
                               ansi   (diff-grids (when-not force? @prev-g) grid c r)]
                           (reset! nodes-a nodes)
                           (reset! prev-g grid)
                           (reset! last-rev rev)
                           (when (not (empty? ansi))
                             ;; Synchronized Output (BSU/ESU) for flicker-free frames
                             (ec.tty/write (str ESC "[?2026h" ansi ESC "[?2026l"))))))))
        sf-map   {:kind :tui
                  :w-atom cols-a
                  :h-atom rows-a
                  :nodes-atom nodes-a
                  :repaint! repaint!
                  :handle-event! (fn [ev]
                                   (let [res (handle-input-event! session @nodes-a (assoc ev :source :tui))]
                                     (repaint! false)
                                     res))}]
    (live/register-surface! session :tui sf-map)
    (ec.tty/raw-enter)
    ;; Hide cursor cleanly (alt screen + SGR mouse + focus/paste already enabled by raw-enter)
    (ec.tty/write (str ESC "[?25l"))
    (repaint! true)
    {:kind :tui
     :poll-fds (fn [] [0])
     :repaint! repaint!
     :step! (fn [poll-ev]
              (let [sw? (or (:sigwinch poll-ev) (ec.tty/sigwinch?))
                    _   (when sw?
                          (let [sz (ec.tty/size)]
                            (reset! cols-a (max 40 (or (:cols sz) 80)))
                            (reset! rows-a (max 16 (or (:rows sz) 24)))
                            (reset! prev-g nil)))
                    stdin-ready? (some #(= % 0) (or (:fds poll-ev) []))
                    raw   (when stdin-ready? (ec.tty/read 4096))
                    quit? (cond
                            (= raw :eof) true
                            (some? raw)
                            (let [events (parse-input-bytes raw)]
                              (reduce (fn [q? e]
                                        (if q?
                                          true
                                          (let [r (= :quit (handle-input-event! session @nodes-a (assoc e :source :tui)))]
                                            ;; Only refresh nodes mid-burst on mouse/focus/palette transitions, not per typed char!
                                            (when (and (not r) (= (:type e) :mouse))
                                              (repaint! false))
                                            r)))
                                      false
                                      events))
                            :else false)]
                (when-not quit?
                  (repaint! sw?))
                (if quit? :quit :ok)))
     :close! (fn []
               (when-not @closed?
                 (reset! closed? true)
                 (live/unregister-surface! session :tui)
                 (ec.tty/write (str ESC "[?25h" ESC "[0m"))
                 (ec.tty/raw-exit)))}))

(defn run!
  "Run `session` interactively in the terminal with SGR mouse + truecolor diffing
   + optional live REPL socket (`:repl-port` / `:repl-socket`)."
  [session opts]
  (swap! (:ui session) assoc :target :tui)
  (let [repl-srv (live/start-repl-server! {:port (:repl-port opts)
                                           :socket (:repl-socket opts)})
        h        (attach! session opts)]
    (try
      (loop []
        (let [pfds (into ((:poll-fds h)) (live/repl-poll-fds repl-srv))
              ev   (ec.pty/poll [] pfds 25)
              _    (live/poll-repl-server! repl-srv session)
              res  ((:step! h) ev)]
          (if (= res :quit)
            :ok
            (recur))))
      (finally
        ((:close! h))
        (live/stop-repl-server! repl-srv)))))
