;; ecwm/ui.ec — loom-mux's Work rail as ecwm's sidebar.
;;
;; With ECWM_LOOM_SOCKET set, ecwm is the loom-mux desktop: a glass sidebar
;; on the left shows the Work rail (Triage / Inbox / Projects, grouped rows,
;; status glyphs, jump hints) and windows tile to its right. loom-mux owns the
;; rail's state; the sidebar reads it (`desktop-view`, ~2 Hz, answered in one
;; line while nothing changed) and sends what the user did (`desktop-act`).
;; Requests are one-shot Unix-socket exchanges polled by the main loop, so a
;; slow daemon never stalls a frame.
;;
;; The selected session itself shows in the stage window: a terminal running
;; `loom-mux attach --stage` (ECWM_LOOM_STAGE), which follows the rail cursor.
;; loom-mux has one client at a time, so the stage opens by itself only while
;; no terminal is attached; opening a session from the sidebar opens it anyway
;; (the desktop takes over, as attaching from another terminal would).
(ns ecwm.loom
  (:require [clojure.string :as str]
            [ecwm.shaders :as sh]))

(def poll-ms 500)
(def stage-retry-ms 8000)
(def margin 12)
(def top 60)            ; level with the windows (wm/bar-h + 6)
(def head-h 74)         ; view pills + mode pills
(def foot-h 26)
(def hdr-h 32)
(def item-h 46)
(def fold-h 30)
(def stage-app-id "loom-stage")

(defn- env [k] (let [v (ec.sys/env k)] (when-not (str/blank? (str (or v ""))) (str v))))

(defn- env-int [k]
  (let [n (try (ec.data.codec.json/decode (str (env k))) (catch _ nil))] (when (number? n) (int n))))

(defn init
  "The sidebar's starting state, or nil when ecwm is not the loom desktop."
  []
  (when-let [sock (env "ECWM_LOOM_SOCKET")]
    {:sock sock
     :width (max 240 (min 520 (or (env-int "ECWM_LOOM_WIDTH") 340)))
     :stage-cmd (env "ECWM_LOOM_STAGE")
     :model nil :rev nil :fd nil :buf "" :queued nil
     :sent-ms 0 :stage-ms -100000 :collapsed? false}))

(defn enabled? [st] (some? (:loom st)))

(defn shown? [st] (and (enabled? st) (not (get-in st [:loom :collapsed?]))))

(defn work-x
  "Where windows start: right of the sidebar when it shows."
  [st]
  (if (shown? st) (+ margin (get-in st [:loom :width])) 0))

(defn fd [st] (get-in st [:loom :fd]))

;; ── RPC ──────────────────────────────────────────────────────────────────────

(defn- send! [state-atom msg now]
  (let [lm (:loom @state-atom)
        c (try (ec.unix/try-connect (:sock lm)) (catch _ nil))]
    (if (and c (>= c 0))
      (do (ec.unix/write c (str (ec.data.codec.json/encode msg) "\n"))
          (swap! state-atom update :loom assoc :fd c :buf "" :sent-ms now))
      (swap! state-atom update :loom assoc :sent-ms now :err "loom-mux is not running"))))

(defn- adopt! [state-atom reply]
  (let [m (try (ec.data.codec.json/decode reply) (catch _ nil))]
    (cond
      (not (map? m)) nil
      (get m "same") nil
      (get m "ok")
      (swap! state-atom (fn [st] (-> st
                                     (update :loom assoc :model m :rev (get m "rev") :err nil)
                                     (assoc :dirty? true)))))))

(defn on-readable!
  "Read the in-flight reply; when it is whole, adopt it and send what queued."
  [state-atom now]
  (when-let [c (fd @state-atom)]
    (let [chunk (ec.unix/read c 262144)]
      (when (some? chunk)
        (let [buf (str (get-in @state-atom [:loom :buf]) (if (= chunk :eof) "" (str chunk)))
              nl (str/index-of buf "\n")]
          (if (or nl (= chunk :eof))
            (do (try (ec.unix/close c) (catch _ nil))
                (swap! state-atom update :loom assoc :fd nil :buf "")
                (adopt! state-atom (if nl (subs buf 0 nl) buf))
                (when-let [q (get-in @state-atom [:loom :queued])]
                  (swap! state-atom update :loom assoc :queued nil)
                  (send! state-atom q now)))
            (swap! state-atom update :loom assoc :buf buf)))))))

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
       (catch e (println "[ecwm.loom] launch failed:" e) false)))

(defn- stage-window? [st]
  (some (fn [w] (= (:app-id w) stage-app-id)) (vals (:windows st))))

(defn ensure-stage!
  "Open the stage window unless one is up. Unasked (`take?` false) only while
   no loom-mux client is attached: never take over someone's terminal."
  [state-atom now take?]
  (let [st @state-atom lm (:loom st) m (:model lm)]
    (when (and (:stage-cmd lm) m
               (not (get m "stage-client"))
               (or take? (not (get m "client")))
               (not (stage-window? st))
               (>= (- now (:stage-ms lm)) (if take? 1500 stage-retry-ms)))
      (swap! state-atom assoc-in [:loom :stage-ms] now)
      (launch! ["/bin/sh" "-c" (:stage-cmd lm)]))))

(defn act!
  "Send a gesture to loom-mux (queued behind a request in flight)."
  [state-atom msg]
  (when (enabled? @state-atom)
    (when (= (get msg :act) "open") (ensure-stage! state-atom (ec.lang.time/monotonic) true))
    (let [msg (assoc msg :op "desktop-act")]
      (if (fd @state-atom)
        (swap! state-atom assoc-in [:loom :queued] msg)
        (send! state-atom msg (ec.lang.time/monotonic))))))

(defn tick!
  "Poll the rail; keep the stage window open."
  [state-atom now]
  (let [lm (:loom @state-atom)]
    (when lm
      (when (and (nil? (:fd lm)) (>= (- now (:sent-ms lm)) poll-ms))
        (send! state-atom {:op "desktop-view" :rev (:rev lm)} now))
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
  (let [view (get m "view")]
    ;; View pills: 1 Triage · 2 Inbox · 3 Projects
    (loop [navs (get m "nav") cx (+ x 12)]
      (when-let [n (first navs)]
        (let [label (str (get n "key") " " (str/upper-case (get n "label"))
                         (if (str/blank? (get n "badge")) "" (str " " (get n "badge"))))
              a [:loom {:act "view" :view (get n "id")}]
              pw (pill! fb cx (+ y 12) label (= (get n "id") view) (= a hov) pal)]
          (swap! hits conj {:x cx :y (+ y 12) :w pw :h 24 :action a})
          (recur (rest navs) (+ cx pw 6)))))
    ;; Second line: grouping (triage), what the view does, or the filter
    (let [ly (+ y 44)]
      (cond
        (or (get m "filtering") (not (str/blank? (get m "filter"))))
        (ec.gfx/draw-text fb (+ x 14) (+ ly 8)
                          (str "/" (get m "filter") (if (get m "filtering") "_" "  · Esc clears")) (:accent pal) 1)

        (= view "triage")
        (let [mode (get m "mode")
              opts [["o" "PROJECT" "project" {:act "key" :keys "o"}]
                    ["s" "STATUS" "status" {:act "key" :keys "s"}]
                    ["P" (str "PARKED " (get m "parked")) "parked" {:act "parked"}]]]
          (loop [os opts cx (+ x 12)]
            (when-let [[k lbl id a] (first os)]
              (let [pw (pill! fb cx ly (str k " " lbl) (= mode id) (= [:loom a] hov) pal)]
                (swap! hits conj {:x cx :y ly :w pw :h 24 :action [:loom a]})
                (recur (rest os) (+ cx pw 6))))))

        (= view "inbox")
        (ec.gfx/draw-text fb (+ x 14) (+ ly 8) "WHOSE MOVE FIRST - Z FOLDED" (:muted pal) 1)

        :else
        (ec.gfx/draw-text fb (+ x 14) (+ ly 8) "RECENT PROJECTS - / SEARCH" (:muted pal) 1)))))

(defn- draw-row! [fb r x y w pal clip hits hov]
  (condp = (get r "k")
    "hdr"
    (let [c (tone-color pal (get r "tone"))]
      (text! fb (+ x 16) (+ y 13) (fit (str/upper-case (str (get r "label"))) "sans-bold" 10 (- w 70))
             c "sans-bold" 10 [(nth clip 0) (nth clip 1) (- w 50) (nth clip 3)])
      (ec.gfx/fill-rect fb (+ x 16) (+ y 29) (- w 32) 1 0x14ffffff)
      (when (get r "here")
        (ec.gfx/draw-text fb (+ x w -30) (+ y 14) "+" (:accent pal) 1)
        (swap! hits conj {:x (+ x w -40) :y y :w 32 :h hdr-h
                          :action [:loom {:act "new" :idx (get r "first")}]})))

    "fold"
    (do (ec.gfx/draw-text-clipped fb (+ x 14) (+ y 11) (pixel-safe (get r "label")) (:muted pal) 1
                                  (nth clip 0) (nth clip 1) (nth clip 2) (nth clip 3))
        (swap! hits conj {:x x :y y :w w :h fold-h :action [:loom {:act (get r "act")}]}))

    "item"
    (let [sel? (get r "sel")
          sc (state-color pal (get r "state"))
          ix (+ x 8) iw (- w 16)
          age (str (get r "age"))
          age-w (text-w age "sans" 11)
          tx (+ ix 34)
          title-w (- (+ ix iw) tx age-w 14)
          act [:loom {:act (if sel? "open" "select") :idx (get r "idx")}]]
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

(defn- first-items
  "Give each project header the index of its first session (for its +)."
  [rows]
  (let [n (count rows)]
    (vec (map-indexed (fn [i r]
                        (if (= (get r "k") "hdr")
                          (assoc r "first" (some (fn [j] (let [x (nth rows j)] (when (= (get x "k") "item") (get x "idx"))))
                                                 (range (inc i) n)))
                          r))
                      rows))))

(defn chrome
  "The sidebar's glass as [key draw!] for the cached backdrop: windows never
   cover it, so it blurs only the backdrop and need not be redrawn per frame."
  [st]
  (when (shown? st)
    (let [th (:theme st) cfg (:shader-cfg st)
          x margin y top w (get-in st [:loom :width]) h (- (:height st) top margin)]
      [[x y w h (:glass? cfg) (:blur cfg)]
       (fn [fb] (sh/island! fb x y w h th cfg))])))

(defn render!
  "Draw the sidebar's contents over its glass (see `chrome`); returns its
   hit rectangles."
  [fb st]
  (if-not (shown? st)
    []
    (let [lm (:loom st)
          m (:model lm)
          th (:theme st) cfg (:shader-cfg st) pal (sh/palette th)
          x margin y top w (:width lm) h (- (:height st) top margin)
          hits (atom [])]
      (if-not m
        (ec.gfx/draw-text fb (+ x 16) (+ y 20)
                          (or (:err lm) "CONNECTING TO LOOM-MUX…") (:muted pal) 1)
        (let [rows (first-items (vec (get m "rows")))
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
                              (get {"inbox" "NO STATION THREADS" "projects" "NO RECENT PROJECTS"}
                                   (get m "view") "ALL CLEAR - ALT+N LAUNCHES AN AGENT") (:muted pal) 1))
          ;; Footer: what the keys do (they work in the stage window)
          (ec.gfx/fill-rect fb (+ x 12) (+ y h (- foot-h) -2) (- w 24) 1 0x22ffffff)
          (ec.gfx/draw-text-clipped fb (+ x 14) (+ y h (- foot-h) 8)
                                    (pixel-safe
                                      (if (= (get m "focus") "stage")
                                        "IN SESSION - ESC LEAVES"
                                        (str (if (str/blank? (get m "summary")) "" (str (get m "summary") "  "))
                                             "CLICK SELECTS - AGAIN OPENS")))
                                    (:muted pal) 1 x y (- w 14) h)
          (swap! scroll-state assoc :scroll scroll)))
      @hits)))

(defn wheel!
  "Scroll the sidebar body by `dy` pixels."
  [state-atom dy]
  (swap! scroll-state update :scroll (fn [v] (max 0 (+ v dy))))
  (swap! state-atom assoc :dirty? true))

(defn inside? [st px py]
  (and (shown? st) (>= px margin) (< px (+ margin (get-in st [:loom :width])))
       (>= py top) (< py (- (:height st) margin))))

(defn toggle! [state-atom]
  (swap! state-atom (fn [st] (-> st (update-in [:loom :collapsed?] not) (assoc :dirty? true)))))
