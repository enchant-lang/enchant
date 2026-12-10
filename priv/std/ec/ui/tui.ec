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

;; ── 2D Cell Buffer (flat vector of [ch fg bg bold? dim?]) ───────────────────

(defn make-grid [cols rows default-fg default-bg]
  (let [cell [" " default-fg default-bg false false]
        total (* cols rows)]
    (vec (repeat total cell))))

(defn- put-cell! [grid-a cols rows x y ch fg bg bold? dim?]
  (when (and (>= x 0) (< x cols) (>= y 0) (< y rows))
    (let [idx (+ (* y cols) x)
          prev (nth @grid-a idx)
          eff-bg (or bg (nth prev 2))
          eff-fg (or fg (nth prev 1))]
      (swap! grid-a assoc idx [ch eff-fg eff-bg bold? dim?]))))

(defn- fill-rect! [grid-t cols rows [x y w h] [cx cy cw ch] bg]
  (when (and bg (pos? w) (pos? h))
    (let [x0 (max 0 (max x cx))
          y0 (max 0 (max y cy))
          x1 (min cols (min (+ x w) (+ cx cw)))
          y1 (min rows (min (+ y h) (+ cy ch)))]
      (loop [py y0]
        (when (< py y1)
          (loop [px x0]
            (when (< px x1)
              (put-cell! grid-t cols rows px py " " nil bg false false)
              (recur (inc px))))
          (recur (inc py)))))))

(defn- draw-border! [grid-t cols rows [x y w h] [cx cy cw ch] fg bg rounded?]
  (when (and fg (>= w 2) (>= h 2))
    (let [tl (if rounded? "╭" "┌")
          tr (if rounded? "╮" "┐")
          bl (if rounded? "╰" "└")
          br (if rounded? "╯" "┘")
          hz "─"
          vt "│"
          in-clip? (fn [px py]
                     (and (>= px cx) (< px (+ cx cw))
                          (>= py cy) (< py (+ cy ch))))
          x2 (+ x w -1)
          y2 (+ y h -1)]
      (when (in-clip? x y)   (put-cell! grid-t cols rows x  y  tl fg bg false false))
      (when (in-clip? x2 y)  (put-cell! grid-t cols rows x2 y  tr fg bg false false))
      (when (in-clip? x y2)  (put-cell! grid-t cols rows x  y2 bl fg bg false false))
      (when (in-clip? x2 y2) (put-cell! grid-t cols rows x2 y2 br fg bg false false))
      (loop [px (inc x)]
        (when (< px x2)
          (when (in-clip? px y)  (put-cell! grid-t cols rows px y  hz fg bg false false))
          (when (in-clip? px y2) (put-cell! grid-t cols rows px y2 hz fg bg false false))
          (recur (inc px))))
      (loop [py (inc y)]
        (when (< py y2)
          (when (in-clip? x py)  (put-cell! grid-t cols rows x  py vt fg bg false false))
          (when (in-clip? x2 py) (put-cell! grid-t cols rows x2 py vt fg bg false false))
          (recur (inc py)))))))

(defn- draw-text-line! [grid-t cols rows x y s [cx cy cw ch] fg bg bold? dim?]
  (when (and (>= y cy) (< y (+ cy ch)) (>= y 0) (< y rows))
    (let [src (str (or s ""))
          n   (count src)
          max-x (min cols (+ cx cw))]
      (loop [i 0]
        (let [px (+ x i)]
          (when (and (< i n) (< px max-x))
            (when (and (>= px cx) (>= px 0))
              (put-cell! grid-t cols rows px y (subs src i (inc i)) fg bg bold? dim?))
            (recur (inc i))))))))

(defn paint-nodes
  "Paint laid-out nodes from `ec.ui.layout/layout-tree` into a 2D cell grid."
  [nodes cols rows th ui-state]
  (let [base-bg (get-in th [:surfaces :base])
        base-fg (get-in th [:inks :text])
        focus-k (:focus ui-state)
        hover-k (:hover ui-state)
        cursors (or (:cursors ui-state) {})
        grid-t  (atom (make-grid cols rows base-fg base-bg))]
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
                cur   (layout/clamp-cursor val-s (or (get cursors k) (count val-s)))
                hscroll (max 0 (- cur (max 0 (- iw 2))))
                vis   (if (< hscroll (count shown)) (subs shown hscroll) "")]
            (draw-text-line! grid-t cols rows ix iy vis iclip fg (:bg c) false empty-v?)
            (when focused?
              (let [cx-pos (+ ix (- cur hscroll))
                    ch-at  (if (< cur (count val-s)) (subs val-s cur (inc cur)) " ")]
                (when (and (>= cx-pos ix) (< cx-pos (+ ix iw)))
                  (put-cell! grid-t cols rows cx-pos iy ch-at
                             (get-in th [:surfaces :base]) (get-in th [:lines :focus]) true false)))))

          (= kind :textarea)
          (let [val-s   (str (or (:value nd) ""))
                lines   (or (:lines nd) [""])
                cur     (layout/clamp-cursor val-s (or (get cursors k) (count val-s)))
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
                text-w  (max 1 (- iw gutter-w))]
            (loop [row 0]
              (when (< row ih)
                (let [li (+ sy row)
                      py (+ iy row)]
                  (when (< li (count lines))
                    (let [lnum  (str (inc li))
                          pad-l (str (apply str (repeat (max 0 (- 3 (count lnum))) " ")) lnum " ")
                          ln-s  (nth lines li)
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
                      (when (and focused? (= li cur-ln))
                        (let [cx-pos (+ text-x (- cur-col hscr))
                              ch-at  (if (< cur-col (count ln-s)) (subs ln-s cur-col (inc cur-col)) " ")]
                          (when (and (>= cx-pos text-x) (< cx-pos (+ text-x text-w)))
                            (put-cell! grid-t cols rows cx-pos py ch-at
                                       (get-in th [:surfaces :base]) (get-in th [:lines :focus]) true false))))))
                  (recur (inc row))))))

          :else nil)))
    @grid-t))

;; ── Frame-to-Frame ANSI Truecolor Diff Emitter ──────────────────────────────

(defn- cell-sgr [[_ fg bg bold? dim?]]
  (let [parts (cond-> ["0"]
                bold? (conj "1")
                dim?  (conj "2")
                fg    (conj (theme/rgb->ansi-fg fg))
                bg    (conj (theme/rgb->ansi-bg bg)))]
    (str ESC "[" (str/join ";" parts) "m")))

(defn diff-grids
  "Compute minimal ANSI escape string transforming `prev` grid into `next` grid."
  [prev next cols rows]
  (let [full? (or (nil? prev) (not= (count prev) (count next)))
        out   (atom [])
        last-sgr (atom nil)
        last-pos (atom [-1 -1])]
    (loop [y 0]
      (when (< y rows)
        (loop [x 0]
          (when (< x cols)
            (let [idx (+ (* y cols) x)
                  nc  (nth next idx)
                  pc  (when-not full? (nth prev idx))]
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
            (recur (inc x))))
        (recur (inc y))))
    (when (seq @out)
      (swap! out conj (str ESC "[0m")))
    (apply str @out)))

(defn grid->plain-text
  "Convert a 2D cell grid into newline-separated plain text (great for headless tests)."
  [grid cols rows]
  (str/join "\n"
            (mapv (fn [y]
                    (apply str
                           (mapv (fn [x] (nth (nth grid (+ (* y cols) x)) 0))
                                 (range cols))))
                  (range rows))))

(defn render-headless
  "Render `session` into a TUI cell grid & plain-text snapshot without touching stdout."
  [session cols rows]
  (let [hiccup (live/render-hiccup session)
        ui     @(:ui session)
        th     (theme/get-theme @(:theme session))
        nodes  (layout/layout-tree hiccup cols rows layout/tui-metrics (:scrolls ui))
        grid   (paint-nodes nodes cols rows th ui)]
    {:nodes nodes
     :grid  grid
     :text  (grid->plain-text grid cols rows)
     :ansi  (diff-grids nil grid cols rows)}))

;; ── Raw-TTY Input Parser (Keys + SGR Mouse) ─────────────────────────────────

(defn- parse-int-safe [s]
  (try (int (read-string s)) (catch _ 0)))

(defn parse-input-bytes
  "Parse raw terminal input bytes/string into a vector of portable input events:
   `{:type :key :key :char|:enter|:backspace|:tab|:esc|:up|:down|:left|:right|:home|:end|:delete :ch s :ctrl? bool}`
   or `{:type :mouse :action :down|:up|:wheel-up|:wheel-down :x col :y row}`."
  [raw]
  (let [s (if (string? raw) raw (str raw))
        n (count s)]
    (loop [i 0 out []]
      (if (>= i n)
        out
        (let [b (ec.bytes/at s i)]
          (cond
            ;; Escape / CSI sequence
            (= b 27)
            (cond
              (>= (inc i) n)
              (recur (inc i) (conj out {:type :key :key :esc}))

              (= (ec.bytes/at s (inc i)) 91) ;; '[' -> CSI
              (let [j (+ i 2)]
                (cond
                  ;; SGR Mouse: ESC [ < btn ; col ; row M/m
                  (and (< j n) (= (ec.bytes/at s j) 60))
                  (let [end-i (loop [k (inc j)]
                                (if (>= k n)
                                  k
                                  (let [c (ec.bytes/at s k)]
                                    (if (or (= c 77) (= c 109)) k (recur (inc k))))))]
                    (if (< end-i n)
                      (let [body  (subs s (inc j) end-i)
                            parts (str/split body ";")
                            btn   (parse-int-safe (nth parts 0 "0"))
                            mx    (dec (parse-int-safe (nth parts 1 "1")))
                            my    (dec (parse-int-safe (nth parts 2 "1")))
                            down? (= (ec.bytes/at s end-i) 77)
                            act   (cond
                                    (= btn 64) :wheel-up
                                    (= btn 65) :wheel-down
                                    (>= btn 32) :move
                                    (and (= btn 0) down?) :down
                                    :else :up)]
                        (recur (inc end-i) (conj out {:type :mouse :action act :x mx :y my})))
                      (recur n out)))

                  ;; Standard CSI sequences
                  (< j n)
                  (let [c1 (ec.bytes/at s j)]
                    (case c1
                      65 (recur (inc j) (conj out {:type :key :key :up}))
                      66 (recur (inc j) (conj out {:type :key :key :down}))
                      67 (recur (inc j) (conj out {:type :key :key :right}))
                      68 (recur (inc j) (conj out {:type :key :key :left}))
                      72 (recur (inc j) (conj out {:type :key :key :home}))
                      70 (recur (inc j) (conj out {:type :key :key :end}))
                      90 (recur (inc j) (conj out {:type :key :key :shift-tab}))
                      51 (if (and (< (inc j) n) (= (ec.bytes/at s (inc j)) 126))
                           (recur (+ j 2) (conj out {:type :key :key :delete}))
                           (recur (inc j) out))
                      53 (if (and (< (inc j) n) (= (ec.bytes/at s (inc j)) 126))
                           (recur (+ j 2) (conj out {:type :key :key :pgup}))
                           (recur (inc j) out))
                      54 (if (and (< (inc j) n) (= (ec.bytes/at s (inc j)) 126))
                           (recur (+ j 2) (conj out {:type :key :key :pgdn}))
                           (recur (inc j) out))
                      (recur (inc j) out)))

                  :else
                  (recur n (conj out {:type :key :key :esc}))))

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
            (let [ch (subs "abcdefghijklmnopqrstuvwxyz" (dec b) b)]
              (recur (inc i) (conj out {:type :key :key :char :ch ch :ctrl? true})))

            ;; Printable ASCII / UTF-8
            (>= b 32)
            (recur (inc i) (conj out {:type :key :key :char :ch (subs s i (inc i)) :ctrl? false}))

            :else
            (recur (inc i) out)))))))

;; ── Portable Event Handling (shared logic with GUI!) ────────────────────────

(defn find-node-by-key [nodes k]
  (some (fn [nd] (when (= (:key nd) k) nd)) nodes))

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
            gui?   (= (:target @ui-atom) :gui)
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
                    (live/dispatch! session ev-term)))
                :ok))]
        (cond
          ;; Quit (Ctrl-Q always quits; Ctrl-C quits in TUI or outside text inputs so Ctrl-C copies in GUI!)
          (or (= action :app/quit)
              (and ctl? (= ch "c") (or (not gui?) (not in-ed?))))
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
          (let [val-s (str (or (:value fnd) ""))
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
              (let [val-s  (str (or (:value fnd) ""))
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

;; ── Interactive Raw-TTY Event Loop ──────────────────────────────────────────

(defn run!
  "Run `session` interactively in the terminal with SGR mouse + truecolor diffing
   + optional live REPL socket (`:repl-port` / `:repl-socket`)."
  [session opts]
  (swap! (:ui session) assoc :target :tui)
  (let [repl-srv (live/start-repl-server! {:port (:repl-port opts)
                                           :socket (:repl-socket opts)})
        sz0      (ec.tty/size)
        cols-a   (atom (max 40 (or (:cols sz0) 80)))
        rows-a   (atom (max 16 (or (:rows sz0) 24)))
        prev-g   (atom nil)
        nodes-a  (atom [])
        last-rev (atom -1)
        repaint! (fn [force?]
                   (let [rev @(:rev session)]
                     (when (or force? (not= rev @last-rev))
                       (let [hiccup (live/render-hiccup session)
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
                         (when-let [sa (:surface session)]
                           (reset! sa {:kind :tui
                                       :w-atom cols-a
                                       :h-atom rows-a
                                       :nodes-atom nodes-a
                                       :repaint! repaint!
                                       :handle-event! (fn [ev]
                                                        (let [res (handle-input-event! session @nodes-a ev)]
                                                          (repaint! true)
                                                          res))}))
                         (when (not (empty? ansi))
                           (ec.tty/write ansi))))))]
    (reset! (:surface session)
            {:kind :tui
             :w-atom cols-a
             :h-atom rows-a
             :nodes-atom nodes-a
             :repaint! repaint!
             :handle-event! (fn [ev]
                              (let [res (handle-input-event! session @nodes-a ev)]
                                (repaint! false)
                                res))})
    (ec.tty/raw-enter)
    ;; Alt screen + hide cursor + enable SGR mouse tracking
    (ec.tty/write (str ESC "[?1049h" ESC "[?25l" ESC "[?1000h" ESC "[?1006h" ESC "[2J"))
    (try
      (repaint! true)
      (loop []
        (let [pfds (into [0] (live/repl-poll-fds repl-srv))
              ev   (ec.pty/poll [] pfds 25)
              _    (live/poll-repl-server! repl-srv session)
              sw?  (or (:sigwinch ev) (ec.tty/sigwinch?))
              _    (when sw?
                     (let [sz (ec.tty/size)]
                       (reset! cols-a (max 40 (or (:cols sz) 80)))
                       (reset! rows-a (max 16 (or (:rows sz) 24)))
                       (reset! prev-g nil)))
              raw  (ec.tty/read 4096)
              quit? (if (and (some? raw) (not= raw :eof))
                      (let [events (parse-input-bytes raw)
                            multi? (> (count events) 1)]
                        (reduce (fn [q? e]
                                  (if q?
                                    true
                                    (let [r (= :quit (handle-input-event! session @nodes-a e))]
                                      (when (and (not r) multi?)
                                        (repaint! false))
                                      r)))
                                false
                                events))
                      (= raw :eof))]
          (if quit?
            :ok
            (do
              (repaint! sw?)
              (recur)))))
      (finally
        (live/stop-repl-server! repl-srv)
        ;; Restore terminal cleanly
        (ec.tty/write (str ESC "[?1006l" ESC "[?1000l" ESC "[?25h" ESC "[0m" ESC "[?1049l"))
        (ec.tty/raw-exit)))))
