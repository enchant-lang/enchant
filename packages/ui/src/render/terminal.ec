;; Enchant Portable UI — Interactive Truecolor TUI Backend (`ui.render.terminal`).
;;
;; Renders the EXACT SAME Hiccup + `:look` + Loom Parts/Motifs tree via
;; `ui.render.engine.layout` (cell metrics) into a 2D cell grid with frame-to-frame ANSI
;; diffing, SGR mouse hit-testing, focus traversal, multiline text editing, and
;; live REPL socket polling (immediate repaint on every REPL eval!).
(ns ^:native ui.render.terminal
  (:require [clojure.string :as str]
            [ec.system.memory.scope :as scope]
            [ui.input.text :as ed]
            [ui.render.input :as km]
            [ui.render.engine.layout :as layout]
            [ui.render.session   :as live]
            [ui.render.appearance :as appearance]
            [ui.style.theme  :as theme]))

(def ^:private ESC "\u001b")

;; ── 2D Cell Buffer (vector of `rows` row-vectors of [ch fg bg bold? dim?]) ──

(defn make-grid [cols rows default-fg default-bg]
  (let [cell [" " default-fg default-bg false false]
        row  (vec (repeat cols cell))]
    (vec (repeat rows row))))

(defn- put-cell! [grid cols rows x y ch fg bg bold? dim?]
  (when (and (>= x 0) (< x cols) (>= y 0) (< y rows))
    (let [rv (nth @grid y)
          prev   (nth rv x)
          eff-bg (or bg (nth prev 2))
          eff-fg (or fg (nth prev 1))]
      (swap! grid assoc y (assoc rv x [ch eff-fg eff-bg bold? dim?])))))

(defn- fill-rect! [grid cols rows [x y w h] [cx cy cw ch] bg]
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
              (let [row (if full-row?
                          blank-span
                          (let [rv (nth @grid py)]
                            (into (into (subvec rv 0 x0) blank-span) (subvec rv x1))))]
                (swap! grid assoc py row))
              (recur (inc py)))))))))

(defn- draw-border! [grid cols rows [x y w h] [cx cy cw ch] fg bg rounded?]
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
                           (let [rv (nth @grid py)
                                 sx0 (max 0 (max x cx))
                                 sx1 (min cols (min (inc x2) cx1))]
                             (when (< sx0 sx1)
                               (swap! grid assoc py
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
              (let [rv (nth @grid py)
                    rv1 (if left-ok?
                          (let [prev (nth rv x)]
                            (assoc rv x [vt fg (or bg (nth prev 2)) false false]))
                          rv)
                    rv2 (if right-ok?
                          (let [prev (nth rv1 x2)]
                            (assoc rv1 x2 [vt fg (or bg (nth prev 2)) false false]))
                          rv1)]
                (swap! grid assoc py rv2))
              (recur (inc py)))))))))

(defn- draw-text-line! [grid cols rows x y s [cx cy cw ch] fg bg bold? dim?]
  (when (and (>= y cy) (< y (+ cy ch)) (>= y 0) (< y rows))
    (let [src   (str (or s ""))
          n     (count src)
          min-x (max 0 cx)
          max-x (min cols (+ cx cw))
          i0    (max 0 (- min-x x))
          i1    (min n (- max-x x))]
      (when (< i0 i1)
        (let [rv (nth @grid y)]
          (swap! grid assoc y
                  (loop [i i0 acc rv]
                    (if (>= i i1)
                      acc
                      (let [px   (+ x i)
                            prev (nth acc px)
                            efg  (or fg (nth prev 1))
                            ebg  (or bg (nth prev 2))]
                        (recur (inc i)
                               (assoc acc px [(subs src i (inc i)) efg ebg bold? dim?])))))))))))

(defn- paint-into! [grid-t nodes cols rows th ui-state]
  (let [focus-k (:focus ui-state)
        hover-k (:hover ui-state)]
    (doseq [nd nodes]
      (let [kind     (:kind nd)
            ir       (:ir nd)
            k        (:key nd)
            focused? (and (some? k) (= k focus-k))
            hovered? (and (some? k) (= k hover-k))
            c        (theme/resolve-node-colors th ir focused? hovered?)
            ring-ink (when (:focus-ring? ir) (first (get-in th [:ring :color])))
            rect     (:rect nd)
            inner    (:inner nd)
            clip     (:clip nd)
            iclip    (:inner-clip nd)
            [ix iy iw ih] inner]
        ;; Background fill
        (when (:bg c)
          (fill-rect! grid-t cols rows rect clip (:bg c)))
        ;; Border
        (when (and (pos? (:bw nd)) (or ring-ink (:border c)))
          (draw-border! grid-t cols rows rect clip (or ring-ink (:border c)) (:bg c) (> (:radius c) 2)))
        (doseq [[[x y w h] role] (layout/side-lines nd 1)]
          (let [fg (cond
                     (= role :paint) (:border c)
                     (map? role) (if (keyword? (:color role))
                                   (get-in th [:lines (:color role)])
                                   (theme/resolve-color-rgb th (:color role)))
                     (keyword? role) (get-in th [:lines role])
                     :else (theme/resolve-color-rgb th role))]
            (when fg
              (if (= 1 h)
                (draw-text-line! grid-t cols rows x y (apply str (repeat w "─")) clip fg nil false false)
                (doseq [row (range y (+ y h))]
                  (draw-text-line! grid-t cols rows x row "│" clip fg nil false false))))))
        ;; Content by node kind
        (cond
          (= kind :hr)
          (let [[rx ry rw _] rect]
            (draw-text-line! grid-t cols rows rx ry
                             (apply str (repeat (max 0 rw) "─"))
                             clip (or (:border c) (get-in th [:lines :subtle])) (:bg c) false true))

          (= kind :image)
          (let [lbl (str (or (:alt nd) "[image]"))]
            (draw-border! grid-t cols rows rect clip (or (:border c) (get-in th [:lines :subtle])) (:bg c) false)
            (draw-text-line! grid-t cols rows ix iy lbl iclip (:fg c) (:bg c) false true))

          (= kind :path)
          (draw-text-line! grid-t cols rows ix iy "◈" iclip (:fg c) (:bg c) false false)

          (= kind :canvas)
          (do
            (draw-border! grid-t cols rows rect clip (or (:border c) (get-in th [:lines :accent])) (:bg c) false)
            (draw-text-line! grid-t cols rows ix iy "[gpu-canvas]" iclip (:fg c) (:bg c) true false))

          (or (= kind :text) (= kind :leaf))
          (let [lines (or (:lines nd) [])]
            (loop [i 0]
              (when (< i (count lines))
                (draw-text-line! grid-t cols rows ix (+ iy i) (nth lines i)
                                 iclip (or ring-ink (:fg c)) (:bg c) (:bold? c) (:dim? c))
                (recur (inc i)))))

          (= kind :code)
          (let [g (or (:gutter nd) 0)
                lines (or (:rows nd) [])]
            (loop [i 0]
              (when (and (< i (count lines)) (< i ih))
                (let [r (nth lines i) py (+ iy i)]
                  (when-let [rb (theme/code-fill th (:fill r))]
                    (fill-rect! grid-t cols rows [ix py iw 1] iclip rb))
                  (when (pos? g)
                    (let [num (str (or (:n r) ""))
                          pad (apply str (repeat (max 0 (- g 1 (count num))) " "))]
                      (draw-text-line! grid-t cols rows ix py (str pad num) iclip
                                       (theme/code-ink th (if (:cur? r) :gutter-cur :gutter)) nil (:cur? r) false)
                      (when-let [m (:mark r)]
                        (draw-text-line! grid-t cols rows ix py "▎" iclip (theme/code-ink th m) nil false false))))
                  (loop [runs (:runs r) x (+ ix g)]
                    (when (seq runs)
                      (let [[txt ink fill bold?] (first runs) txt (str txt)]
                        (draw-text-line! grid-t cols rows x py txt iclip (theme/code-ink th ink)
                                         (theme/code-fill th fill) (boolean bold?) false)
                        (recur (rest runs) (+ x (count txt))))))
                  (recur (inc i))))))

          (= kind :input)
          (let [r (first (:rows (ed/cell-viewport nd ui-state 1 1)))
                value (:text r) caret (:caret r) [a b] (:selection r)
                placeholder? (and (empty? (:value nd)) (not focused?))
                fg (if placeholder? (get-in th [:editor :placeholder]) (:fg c))]
            (draw-text-line! grid-t cols rows ix iy (if placeholder? (:placeholder nd) value)
                             iclip fg (:bg c) false placeholder?)
            (doseq [i (range a b)]
              (put-cell! grid-t cols rows (+ ix i) iy (subs value i (inc i)) fg
                         (get-in th [:editor :selection]) false false))
            (when (and (some? caret) (< caret iw))
              (put-cell! grid-t cols rows (+ ix caret) iy
                         (if (< caret (count value)) (subs value caret (inc caret)) " ")
                         (get-in th [:editor :caret-text]) (get-in th [:editor :caret]) true false)))

          (= kind :textarea)
          (let [{:keys [gutter] :as view} (ed/cell-viewport nd ui-state 1 1)
                text-x (+ ix gutter)]
            (doseq [[i r] (map-indexed vector (:rows view))]
              (let [py (+ iy i) txt (:text r) caret (:caret r) [a b] (:selection r)]
                (draw-text-line! grid-t cols rows ix py (:number r) iclip
                                 (get-in th [:editor (if (some? caret) :active-gutter :gutter)])
                                 (:bg c) false true)
                (draw-text-line! grid-t cols rows text-x py txt iclip (:fg c) (:bg c) false false)
                (doseq [j (range a b)]
                  (put-cell! grid-t cols rows (+ text-x j) py (subs txt j (inc j))
                             (:fg c) (get-in th [:editor :selection]) false false))
                (when (some? caret)
                  (put-cell! grid-t cols rows (+ text-x caret) py
                             (if (< caret (count txt)) (subs txt caret (inc caret)) " ")
                             (get-in th [:editor :caret-text]) (get-in th [:editor :caret]) true false)))))

          :else nil)))
    @grid-t))

(defn paint-nodes
  "Paint laid-out nodes from `ui.render.engine.layout/layout-tree` into a 2D row-major cell grid."
  [nodes cols rows th ui-state]
  (let [base (make-grid cols rows (get-in th [:inks :text]) (get-in th [:surfaces :base]))]
    (if (empty? nodes)
      base
      (scope/with-cell base (fn [grid] (paint-into! grid nodes cols rows th ui-state))))))

;; ── Frame-to-Frame ANSI Truecolor Diff Emitter ──────────────────────────────

(defn- cell-sgr [[_ fg bg bold? dim?]]
  (let [parts (cond-> ["0"]
                bold? (conj "1")
                dim?  (conj "2")
                fg    (conj (theme/rgb->ansi-fg fg))
                bg    (conj (theme/rgb->ansi-bg bg)))]
    (str ESC "[" (str/join ";" parts) "m")))

(defn- same-style? [a b]
  (or (= a b)
      (and b (= (nth a 1) (nth b 1)) (= (nth a 2) (nth b 2))
           (= (nth a 3) (nth b 3)) (= (nth a 4) (nth b 4)))))

(defn diff-grids
  "Emit changed cells in cursor order. Share style across rows and gaps."
  [prev next cols rows]
  (let [full? (or (nil? prev) (not= (count prev) (count next)))]
    ;; Prepend fragments in constant time. A new row or skipped cell breaks
    ;; cursor continuity, even when the next cell has the same style.
    (loop [y 0 out () last-cell nil]
      (if (>= y rows)
        (if (empty? out) "" (apply str (reverse (conj out (str ESC "[0m")))))
        (let [row (nth next y)
              old (when-not full? (nth prev y))]
          (if (= row old)
            (recur (inc y) out last-cell)
            (let [[parts style]
                  (loop [x 0 acc out prior last-cell adjacent? false]
                    (if (>= x cols)
                      [acc prior]
                      (let [cell (nth row x)]
                        (if (and old (= cell (nth old x nil)))
                          (recur (inc x) acc prior false)
                          (let [positioned (if adjacent?
                                             acc
                                             (conj acc (str ESC "[" (inc y) ";" (inc x) "H")))
                                styled (if (same-style? cell prior)
                                         positioned
                                         (conj positioned (cell-sgr cell)))]
                            (recur (inc x) (conj styled (nth cell 0)) cell true))))))]
              (recur (inc y) parts style))))))))

(defn grid->plain-text
  "Convert a 2D row-major cell grid into newline-separated plain text (great for headless tests)."
  [grid _cols rows]
  (str/join "\n"
            (mapv (fn [y]
                    (apply str (mapv (fn [cell] (nth cell 0)) (nth grid y))))
                  (range rows))))

(defn- render-cells [session cols rows]
  (let [ui @(:ui session)
        theme-id @(:theme session)
        nodes (layout/layout-in (live/render-hiccup session :tui) [0 0 cols rows]
                                (assoc layout/tui-metrics :theme theme-id :interaction ui)
                                (:scrolls ui) (get-in ui [:page-offset :tui] 0))]
    {:nodes nodes :grid (paint-nodes nodes cols rows (theme/get-theme theme-id (appearance/native-mode session)) ui)}))

(defn render-headless
  "Render the interactive cell frame as plain text and ANSI without touching stdout."
  [session cols rows]
  (let [frame (render-cells session cols rows)
        grid (:grid frame)]
    (assoc frame :text (grid->plain-text grid cols rows) :ansi (diff-grids nil grid cols rows))))

;; ── Raw-TTY Input Parser (Keys + Modifiers + SGR Mouse + Bracketed Paste) ───

(defn- parse-int-safe [s]
  (try (int (read-string s)) (catch _ 0)))

(defn- decode-xterm-mods [mod-num]
  (let [m (max 0 (dec (or mod-num 1)))]
    {:shift? (not= 0 (bit-and m 1))
     :alt?   (not= 0 (bit-and m 2))
     :ctrl?  (not= 0 (bit-and m 4))}))

(defn- char-byte-at [s idx]
  (ec.data.bytes/at (subs s idx (inc idx)) 0))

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
              b  (ec.data.bytes/at ch 0)]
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
  (let [ec @(or (:edit-burst session) EDIT-BURST-CACHE)]
    (if (and ec
             (= (:sid ec) (:id session))
             (= (:key ec) fk)
             (= (:rev ec) @(:rev session)))
      (:text ec)
      (str (or (:value fnd) "")))))

(defn scroll-page!
  "Scroll the outer document, or reveal a focused control. GUI pixels and
   terminal rows belong to different viewports even in one shared session."
  [session nodes target action]
  (when-let [root (first nodes)]
    (let [[_ y _ h] (:rect root) [_ top _ viewport] (:parent-clip root)
          bottom (+ top viewport) line (:line-h root)
          offset (- top y) page (max 1 (- viewport line))
          delta (case action
                  :wheel-up (- (* 3 line)) :wheel-down (* 3 line)
                  :pgup (- page) :pgdn page :home (- offset) :end h
                  (let [[_ start _ size] (:rect action)]
                    (cond (< start top) (- start top)
                          (> (+ start size) bottom) (min (- start top) (- (+ start size) bottom))
                          :else 0)))
          next (max 0 (min (- h viewport) (+ offset delta)))]
      (when (not= offset next)
        (swap! (:ui session) assoc-in [:page-offset target] next)))))

(defn- move-focus! [session nodes target key step]
  (let [next (layout/next-focus nodes key step)]
    (live/focus! session next)
    (when-let [node (and next (find-node-by-key nodes next))]
      (scroll-page! session nodes target node))
    :ok))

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
                (live/focus! session k))
              (cond
                (and (= kind :code) (:on-click-cell attrs))
                (let [[ix iy _ _] (:inner nd)
                      cw (max 1 (or (:char-w nd) 1)) lh (max 1 (or (:line-h nd) 1))]
                  (live/dispatch! session (conj (:on-click-cell attrs)
                                                {:row (quot (- my iy) lh)
                                                 :col (- (quot (- mx ix) cw) (or (:gutter nd) 0))})))

                (contains? #{:textarea :input} kind)
                (let [pos (ed/cell-offset nd @ui-atom 1 1 mx my)]
                  (swap! ui-atom
                         (fn [u]
                           (-> u
                               (assoc-in [:cursors k] pos)
                               (assoc-in [:selections k] (ed/collapse-sel pos))
                               (assoc-in [:follow-caret? k] true)))))

                (:on-click attrs)
                (live/dispatch! session (:on-click attrs))

                :else nil)))

          (or (= act :wheel-up) (= act :wheel-down))
          (if-let [sn (layout/hit-scroll nodes mx my)]
            (let [k (:key sn)
                  d (if (= act :wheel-up) -3 3)]
              (swap! ui-atom update-in [:scrolls k] (fn [v] (max 0 (+ (or v 0) d)))))
            (scroll-page! session nodes :tui act))

          :else nil)
        :ok)

      (contains? #{:key :command} (:type ev))
      (let [k      (:key ev)
            ch     (:ch ev)
            ctl?   (:ctrl? ev)
            fk     (:focus @ui-atom)
            fnd    (when fk (find-node-by-key nodes fk))
            gui?   (or (= (:source ev) :gui)
                       (and (nil? (:source ev)) (= (:target @ui-atom) :gui)))
            target (if gui? :gui :tui)
            ml?    (= :textarea (layout/field-kind fnd))
            in-ed? (contains? #{:textarea :input} (:kind fnd))
            ctxs   (cond
                     (= fk :palette-input) [:palette :input :global]
                     ml?                   [:editor :global]
                     in-ed?                [:input :global]
                     :else                 [:global])
            history (or (:editor-history session) ed/TX-HISTORY)
            action (if (= (:type ev) :command) (:action ev) (km/resolve-action ctxs ev))
            apply-editor-tx!
            (fn [res val-s sel0 record?]
              (let [attrs (:attrs fnd)]
                (when (and record? (:changed? res))
                  (ed/record-tx! history fk val-s sel0 (:text res) (:sel res) (or (:tx-kind res) :edit)))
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
                    (reset! (or (:edit-burst session) EDIT-BURST-CACHE) {:sid (:id session)
                                              :key fk
                                              :rev @(:rev session)
                                              :text (:text res)})))
                :ok))]
        (cond
          ;; A part that owns the keyboard (`:on-key`) receives every key
          ;; while focus is not in a text field: modal editors, games, …
          (and (= (:type ev) :key) (not in-ed?)
               (or (get-in fnd [:attrs :on-key])
                   (some (fn [nd] (get-in nd [:attrs :on-key])) nodes)))
          (let [term (or (get-in fnd [:attrs :on-key])
                         (some (fn [nd] (get-in nd [:attrs :on-key])) nodes))]
            (live/dispatch! session (conj term (select-keys ev [:key :ch :ctrl? :alt? :shift?])))
            (if (:app/quit? @(:state session)) :quit :ok))

          (and (get-in fnd [:attrs :region-mode]) (= k :esc))
          (do (live/finish-edit! session fk false) :ok)
          (and (get-in fnd [:attrs :region-mode]) (= k :enter)
               (or (not ml?) ctl? (:meta? ev)))
          (do (live/finish-edit! session fk true) :ok)

          ;; Quit (Ctrl-Q always quits; Ctrl-C / Ctrl-D quit in TUI or outside text inputs so Ctrl-C copies & Ctrl-D duplicates in GUI!)
          (or (= action :app/quit)
              (and ctl? (or (= ch "c") (= ch "d")) (or (not gui?) (not in-ed?))))
          :quit

          ;; Global / Palette Keymap Actions (live-customizable via `ui.render.input/bind!`!)
          (= action :palette/toggle)
          (do (live/dispatch! session [:palette/toggle])
              (live/focus! session :palette-input)
              :ok)

          (= action :palette/run-selected)
          (do (live/dispatch! session [:palette/run-selected])
              (live/focus! session :org-editor)
              :ok)

          (= action :palette/close)
          (do (live/dispatch! session [:palette/close]) :ok)

          (= action :focus/next)
          (move-focus! session nodes target fk 1)

          (= action :focus/prev)
          (move-focus! session nodes target fk -1)

          ;; Coalesced Per-Editor Undo / Redo (falls back to global history when stack empty!)
          (and ml? (or (= action :editor/undo) (= action :editor/redo)))
          (let [val-s (resolve-node-text session fk fnd)
                sel0  (ed/normalize-sel val-s (or (get-in @ui-atom [:selections fk])
                                                  (get-in @ui-atom [:cursors fk])
                                                  (count val-s)))
                tx    (if (= action :editor/undo)
                        (ed/undo-tx! history fk val-s sel0)
                        (ed/redo-tx! history fk val-s sel0))]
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
          (move-focus! session nodes target fk 1)

          (and (not in-ed?) (contains? #{:pgup :pgdn :home :end} k))
          (do (scroll-page! session nodes target k) :ok)

          ;; Focused text input / textarea (powered by GPUI-inspired `ui.input.text`!)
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
                    res    (ed/apply-edit val-s sel0 (assoc ev :action action) ml? dlay vrows)]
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
                         (let [c @cols-a r @rows-a
                               {:keys [nodes grid]} (render-cells session c r)
                               ansi   (diff-grids (when-not force? @prev-g) grid c r)]
                           (reset! nodes-a nodes)
                           (reset! prev-g grid)
                           (reset! last-rev rev)
                           (when-not (empty? ansi)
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
              (appearance/poll! session)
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
