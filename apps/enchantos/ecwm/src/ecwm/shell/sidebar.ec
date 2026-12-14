(ns ecwm.shell.sidebar
  (:require [ecwm.protocol :as protocol] [clojure.string :as str]
            [ecwm.render.shaders :as sh]))

(def poll-ms 500)
(def stage-retry-ms 8000)
(def margin 12)
(def top 60)            ; level with the windows (wm/bar-h + 6)
(def head-h 74)         ; view pills + mode pills
(def foot-h 26)
(def hdr-h 32)
(def item-h 46)
(def fold-h 30)


(defn- env [k] (let [v (ec.sys/env k)] (when-not (str/blank? (str (or v ""))) (str v))))

(defn- env-int [k]
  (let [n (try (ec.data.json/decode (str (env k))) (catch _ nil))] (when (number? n) (int n))))

(defn init
  "The sidebar's starting state, or nil when ecwm has no provider."
  []
  (when-let [sock (env "ECWM_PROVIDER_SOCKET")]
    {:sock sock
     :width (max 240 (min 520 (or (env-int "ECWM_SIDEBAR_WIDTH") 340)))
     :stage-app-id (env "ECWM_STAGE_APP_ID")
     :stage-argv (try (let [a (ec.data.json/decode (env "ECWM_STAGE_ARGV"))]
                        (when (and (vector? a) (seq a) (every? string? a)) a))
                      (catch _ nil))
     :model nil :rev nil :fd nil :buf "" :queued nil
     :sent-ms 0 :stage-ms -100000 :collapsed? false}))

(defn enabled? [st] (some? (:sidebar st)))

(defn shown? [st] (and (enabled? st) (not (get-in st [:sidebar :collapsed?]))))

(defn work-x
  "Where windows start: right of the sidebar when it shows."
  [st]
  (if (shown? st) (+ margin (get-in st [:sidebar :width])) 0))

(defn fd [st] (get-in st [:sidebar :fd]))

;; ── RPC ──────────────────────────────────────────────────────────────────────

(defn- send! [state-atom msg now]
  (let [lm (:sidebar @state-atom)
        c (try (ec.unix/try-connect (:sock lm)) (catch _ nil))]
    (if (and c (>= c 0))
      (do (ec.unix/write c (str (ec.data.json/encode msg) "\n"))
          (swap! state-atom update :sidebar assoc :fd c :buf "" :sent-ms now))
      (swap! state-atom update :sidebar assoc :sent-ms now :err "Provider unavailable"))))

(declare ensure-stage!)

(defn- adopt! [state-atom reply now]
  (when-let [m (protocol/decode reply (get-in @state-atom [:sidebar :rev]))]
    (when-not (get m "same")
      (swap! state-atom (fn [st] (-> st
                                     (update :sidebar assoc :model m :rev (get m "rev") :err nil)
                                     (assoc :dirty? true))))
      (when (get m "activate") (ensure-stage! state-atom now true)))))

(defn on-readable!
  "Read the in-flight reply; when it is whole, adopt it and send what queued."
  [state-atom now]
  (when-let [c (fd @state-atom)]
    (let [chunk (ec.unix/read c 262144)]
      (when (some? chunk)
        (let [closed? (or (= chunk :eof) (= chunk :closed))
              prev (get-in @state-atom [:sidebar :buf])
              buf (if closed? prev (ec.data.bytes/concat prev chunk))
              nl (ec.data.bytes/index-of buf "\n")]
          (if (or nl closed? (> (ec.data.bytes/size buf) protocol/max-frame))
            (do (try (ec.unix/close c) (catch _ nil))
                (swap! state-atom update :sidebar assoc :fd nil :buf "")
                (when (and nl (<= nl protocol/max-frame))
                  (when-let [line (ec.data.bytes/utf8 (ec.data.bytes/part buf 0 nl))]
                    (adopt! state-atom line now)))
                (when-let [q (get-in @state-atom [:sidebar :queued])]
                  (swap! state-atom update :sidebar assoc :queued nil)
                  (send! state-atom q now)))
            (swap! state-atom update :sidebar assoc :buf buf)))))))

(defn- reap!
  "Collect launchers that exited (each `desktop run` returns at once)."
  []
  (loop [n 0]
    (when (and (< n 16) (some? (try (ec.os/waitid -1) (catch _ nil))))
      (recur (inc n)))))

(defn launch!
  "Run argv detached; the loop reaps it."
  [argv]
  (try (ec.os/clone-exec {:argv (vec argv)}) true
       (catch e (println "[ecwm.shell.sidebar] launch failed:" e) false)))

(defn- stage-window? [st]
  (some (fn [w] (= (:app-id w) (get-in st [:sidebar :stage-app-id]))) (vals (:windows st))))

(defn ensure-stage!
  "Open the stage window unless one is up. Unasked (`take?` false) only while
   no client is attached: never take over someone's terminal."
  [state-atom now take?]
  (let [st @state-atom lm (:sidebar st) m (:model lm)]
    (when (and (:stage-argv lm) (:stage-app-id lm) m
               (not (get m "stage-attached"))
               (or take? (not (get m "occupied")))
               (not (stage-window? st))
               (>= (- now (:stage-ms lm)) (if take? 1500 stage-retry-ms)))
      (swap! state-atom assoc-in [:sidebar :stage-ms] now)
      (launch! (:stage-argv lm)))))

(defn act!
  "Queue a gesture against the revision visible when clicked."
  [state-atom id]
  (when (and (enabled? @state-atom) (string? id))
    (let [msg (protocol/action (get-in @state-atom [:sidebar :rev]) id)]
      (if (fd @state-atom)
        (swap! state-atom assoc-in [:sidebar :queued] msg)
        (send! state-atom msg (ec.core.time/monotonic))))))

(defn tick!
  "Poll the rail; keep the stage window open."
  [state-atom now]
  (let [lm (:sidebar @state-atom)]
    (when lm
      (when (and (:fd lm) (> (- now (:sent-ms lm)) protocol/timeout-ms))
        (try (ec.unix/close (:fd lm)) (catch _ nil))
        (swap! state-atom update :sidebar assoc :fd nil :buf "" :queued nil :err "Provider timed out"))
      (when (and (nil? (:fd lm)) (>= (- now (:sent-ms lm)) poll-ms))
        (send! state-atom (protocol/snapshot (:rev lm)) now))
      (ensure-stage! state-atom now false)
      (reap!))))

;; ── Drawing ─────────────────────────────────────────────────────────────────

(defn- aa?
  "Anti-aliased text when a font was configured; the pixel font otherwise."
  []
  (some? (env "ENCHANT_FONT_SANS")))

(defn- pixel-glyphs
  "The pixel font has no status glyphs; ASCII stand-ins."
  [s]
  (reduce (fn [t [g r]] (str/replace t g r)) (str s)
          [["○" "o"] ["◉" "*"] ["✓" "v"] ["⚡" "!"] ["⚠" "!"] ["⏸" "="] ["▶" ">"] ["•" "*"] ["…" ".."] ["·" "-"]]))

(defn- text!
  "Text whose box starts at (x, y)."
  [fb x y s color kind px clip]
  (let [[cx cy cw ch] clip]
    (if (aa?)
      (ec.gfx/draw-text-aa fb x y s color kind px cx cy cw ch)
      (ec.gfx/draw-text-clipped fb x (+ y 2) (pixel-glyphs s) color 1 cx cy cw ch))))

(defn- text-w [s kind px]
  (if (aa?) (:w (ec.gfx/measure-text s kind px)) (* 8 (count s))))

(defn- fit
  "`s` cut with an ellipsis to fit `w` pixels."
  [s kind px w]
  (let [s (str (or s ""))]
    (if (<= (text-w s kind px) w)
      s
      (loop [n (max 0 (min (count s) (quot w 6)))]
        (let [t (str (subs s 0 n) "…")]
          (if (or (<= n 0) (<= (text-w t kind px) w)) t (recur (dec n))))))))

(defn- tone-color [pal tone]
  (get {"blocked" (:danger pal) "working" (:accent pal) "project" (:accent2 pal)
        "done" (:ok pal) "unread" (:warn pal)}
       tone (:muted pal)))

(defn- state-color [pal state]
  (get {"blocked" (:danger pal) "stuck" (:warn pal) "working" (:accent pal)
        "done" (:ok pal) "unread" (:warn pal)}
       state (:muted pal)))

(defn- row-h [r]
  (get {"hdr" hdr-h "item" item-h "fold" fold-h} (get r "k") 8))

(defn- pixel-safe
  "The bar's pixel font lacks some glyphs; spell them out."
  [s]
  (-> (str s) (str/replace "·" "-") (str/replace "…" "..") (str/replace "▸" ">") (str/replace "▾" "v")))

(defn- pill!
  "A demo pill (lit when active or under the pointer); returns its width."
  [fb x y label active? hover? pal]
  (sh/pill! fb x y nil 24 label :plain active? hover? pal))

;; The body's scroll offset. The wheel moves it; a newly selected row pulls it
;; back so the selection is visible. Frames own it, so render! stays a
;; function of state plus this.
(def ^:private scroll-state (atom {:scroll 0 :sel nil}))

(defn- keep-visible
  "Scroll offset for a body of height `bh`: `scroll` clamped, and moved to
   show the selected row when the selection changed."
  [rows scroll bh]
  (let [ys (vec (reductions + 0 (map row-h rows)))
        total (peek ys)
        sel (first (keep-indexed (fn [i r] (when (get r "sel") i)) rows))
        sel-idx (when sel (get (nth rows sel) "idx"))
        moved? (not= sel-idx (:sel @scroll-state))
        scroll (max 0 (min scroll (max 0 (- total bh))))]
    (swap! scroll-state assoc :sel sel-idx)
    (if (or (nil? sel) (not moved?))
      scroll
      (let [y0 (nth ys sel) y1 (+ y0 item-h)]
        (cond (< y0 scroll) (max 0 (- y0 hdr-h))
              (> y1 (+ scroll bh)) (- y1 bh)
              :else scroll)))))

(defn- draw-head! [fb m x y w pal hits hov]
  (doseq [[items dy] [[(get m "nav") 12] [(get m "controls") 44]]]
    (loop [xs items cx (+ x 12)]
      (when-let [n (first xs)]
        (let [label (str (when (get n "key") (str (get n "key") " "))
                         (get n "label") (when (seq (get n "badge")) (str " " (get n "badge"))))
              a [:sidebar (get n "action")]
              pw (pill! fb cx (+ y dy) label (get n "active") (= a hov) pal)]
          (swap! hits conj {:x cx :y (+ y dy) :w pw :h 24 :action a})
          (recur (rest xs) (+ cx pw 6))))))
  (when (empty? (get m "controls"))
    (ec.gfx/draw-text fb (+ x 14) (+ y 52) (str (get m "hint")) (:muted pal) 1)))

(defn- draw-row! [fb r x y w pal clip hits hov]
  (condp = (get r "k")
    "hdr"
    (let [c (tone-color pal (get r "tone"))]
      (text! fb (+ x 16) (+ y 13) (fit (str/upper-case (str (get r "label"))) "sans-bold" 10 (- w 70))
             c "sans-bold" 10 [(nth clip 0) (nth clip 1) (- w 50) (nth clip 3)])
      (ec.gfx/fill-rect fb (+ x 16) (+ y 29) (- w 32) 1 0x14ffffff)
      (when (get r "action")
        (ec.gfx/draw-text fb (+ x w -30) (+ y 14) "+" (:accent pal) 1)
        (swap! hits conj {:x (+ x w -40) :y y :w 32 :h hdr-h
                          :action [:sidebar (get r "action")]})))

    "fold"
    (do (ec.gfx/draw-text-clipped fb (+ x 14) (+ y 11) (pixel-safe (get r "label")) (:muted pal) 1
                                  (nth clip 0) (nth clip 1) (nth clip 2) (nth clip 3))
        (swap! hits conj {:x x :y y :w w :h fold-h :action [:sidebar (get r "action")]}))

    "item"
    (let [sel? (get r "sel")
          sc (state-color pal (get r "state"))
          ix (+ x 8) iw (- w 16)
          age (str (get r "age"))
          age-w (text-w age "sans" 11)
          tx (+ ix 34)
          title-w (- (+ ix iw) tx age-w 14)
          act [:sidebar (get r "action")]]
      (when (and (not sel?) (= act hov))
        (ec.gfx/rounded-rect fb ix (+ y 2) iw (- item-h 4) 10 0x10ffffff (sh/with-alpha (:accent pal) 0x55) 1
                             (nth clip 0) (nth clip 1) (nth clip 2) (nth clip 3)))
      (when sel?
        (ec.gfx/rounded-rect fb ix (+ y 2) iw (- item-h 4) 10 (:pill-act pal) (:accent pal) 1
                             (nth clip 0) (nth clip 1) (nth clip 2) (nth clip 3))
        (ec.gfx/fill-rect fb (+ ix 1) (+ y 10) 3 (- item-h 20) (:accent pal)))
      ;; Glyph, or the jump keys while a jump is open
      (if-let [h (get r "hint")]
        (do (ec.gfx/fill-rect fb (+ ix 8) (+ y 9) (+ 8 (* 8 (count h))) 18 (:accent2 pal))
            (ec.gfx/draw-text fb (+ ix 12) (+ y 14) h 0xff0b1120 1))
        (text! fb (+ ix 10) (+ y 9) (str (get r "glyph")) sc "sans-bold" 15 clip))
      (when-let [who (get r "who")]
        (text! fb (+ ix 9) (+ y 28) who (:accent2 pal) "sans-bold" 9 clip))
      (text! fb tx (+ y 8) (fit (get r "title") "sans-bold" 13 title-w)
             (if sel? (:fg pal) (if (get r "unread") (:fg pal) 0xffcbd5e1)) "sans-bold" 13 clip)
      (text! fb (- (+ ix iw) age-w 10) (+ y 10) age (if (get r "unread") (:warn pal) (:muted pal)) "sans" 11 clip)
      (text! fb tx (+ y 26) (fit (get r "sub") "sans" 11 (- (+ ix iw) tx 10))
             (if (contains? #{"blocked" "stuck"} (get r "state")) (:danger pal) (:muted pal)) "sans" 11 clip)
      (swap! hits conj {:x ix :y y :w iw :h item-h :action act}))
    nil))

(defn chrome
  "The sidebar's glass as [key draw!] for the cached backdrop: windows never
   cover it, so it blurs only the backdrop and need not be redrawn per frame."
  [st]
  (when (shown? st)
    (let [th (:theme st) cfg (:shader-cfg st)
          x margin y top w (get-in st [:sidebar :width]) h (- (:height st) top margin)]
      [[x y w h (:glass? cfg) (:blur cfg)]
       (fn [fb] (sh/island! fb x y w h th cfg))])))

(defn render!
  "Draw the sidebar's contents over its glass (see `chrome`); returns its
   hit rectangles."
  [fb st]
  (if-not (shown? st)
    []
    (let [lm (:sidebar st)
          m (:model lm)
          th (:theme st) cfg (:shader-cfg st) pal (sh/palette th)
          x margin y top w (:width lm) h (- (:height st) top margin)
          hits (atom [])]
      (if-not m
        (ec.gfx/draw-text fb (+ x 16) (+ y 20)
                          (or (:err lm) "CONNECTING…") (:muted pal) 1)
        (let [rows (get m "rows")
              by (+ y head-h)
              bh (- h head-h foot-h)
              scroll (keep-visible rows (:scroll @scroll-state) bh)
              clip [x by w bh]]
          (draw-head! fb m x y w pal hits (:hover st))
          (ec.gfx/fill-rect fb (+ x 12) (- by 4) (- w 24) 1 0x22ffffff)
          (loop [rs rows ry (- by scroll)]
            (when-let [r (first rs)]
              (let [rh (row-h r)]
                (when (and (> (+ ry rh) by) (< ry (+ by bh)))
                  (let [before (count @hits)]
                    (draw-row! fb r x ry w pal clip hits (:hover st))
                    ;; Rows half out of the body are not clickable outside it.
                    (swap! hits (fn [hs] (into (subvec hs 0 before)
                                               (keep (fn [hh]
                                                       (let [y0 (max by (:y hh)) y1 (min (+ by bh) (+ (:y hh) (:h hh)))]
                                                         (when (> y1 y0) (assoc hh :y y0 :h (- y1 y0)))))
                                                     (subvec hs before)))))))
                (recur (rest rs) (+ ry rh)))))
          (when (empty? rows)
            (ec.gfx/draw-text fb (+ x 16) (+ by 14)
                              (get m "empty" "") (:muted pal) 1))
          ;; Footer: what the keys do (they work in the stage window)
          (ec.gfx/fill-rect fb (+ x 12) (+ y h (- foot-h) -2) (- w 24) 1 0x22ffffff)
          (ec.gfx/draw-text-clipped fb (+ x 14) (+ y h (- foot-h) 8)
                                    (pixel-safe (get m "footer" ""))
                                    (:muted pal) 1 x y (- w 14) h)
          (swap! scroll-state assoc :scroll scroll)))
      @hits)))

(defn wheel!
  "Scroll the sidebar body by `dy` pixels."
  [state-atom dy]
  (swap! scroll-state update :scroll (fn [v] (max 0 (+ v dy))))
  (swap! state-atom assoc :dirty? true))

(defn inside? [st px py]
  (and (shown? st) (>= px margin) (< px (+ margin (get-in st [:sidebar :width])))
       (>= py top) (< py (- (:height st) margin))))

(defn toggle! [state-atom]
  (swap! state-atom (fn [st] (-> st (update-in [:sidebar :collapsed?] not) (assoc :dirty? true)))))
