;; ecinit/ectop.ec — The Enchant equivalent of btop.
;;
;; Full-screen 24-bit ANSI system & ecinit monitor written in pure Enchant:
;;   - Live CPU total + per-core bars + scrolling Unicode sparkline (/proc/stat)
;;   - Live Memory / Cache / Swap bar + Network RX/TX throughput (/proc/meminfo, /proc/net/dev)
;;   - Live ecinit Services panel over /run/ecinit/ctl.sock (interactive: j/k select,
;;     r restart, s start/stop)
;;   - Live Processes panel from /proc (m sort by RAM, p sort by PID)
;;   - Supports `--once` for single-frame snapshot rendering.
(ns ecinit.top
  (:require [clojure.string :as str]
            [ui.render.engine.surface.targets :as tui]))


(defn to-int [s]
  (let [v (try (read-string (str/trim (str s))) (catch e nil))]
    (when (number? v) v)))

(defn ctl-sock [] (str (or (ec.sys/env "ECINIT_RUN_DIR") "/run/ecinit") "/ctl.sock"))

;; 24-bit ANSI palette (Tokyo Night / Enchanted Violet)
(def ESC "\u001b[")
(def RST "\u001b[0m")
(def BOLD "\u001b[1m")
(def DIM "\u001b[2m")
(defn- loom-fg [tone]
  (let [[r g b] (get-in tui/tui-palettes [:loom tone] [226 232 240])]
    (str ESC "38;2;" r ";" g ";" b "m")))
(def C-VIOLET (loom-fg :accent))
(def C-CYAN   (loom-fg :info))
(def C-GREEN  (loom-fg :success))
(def C-YELLOW (loom-fg :warning))
(def C-RED    (loom-fg :danger))
(def C-MUTED  (loom-fg :muted))
(def C-TEXT "\u001b[38;2;226;232;240m")
(def BG-SEL "\u001b[48;2;49;46;129m")

(def SPARKS ["▁" "▂" "▃" "▄" "▅" "▆" "▇" "█"])

(defn read-trim [p]
  (try (str/trim (ec.io.files/read p)) (catch e nil)))

(defn clamp [x lo hi] (max lo (min hi x)))

(defn pad-r [s n]
  (let [s (str s) l (count s)]
    (cond
      (> l n) (subs s 0 (max 0 n))
      (< l n) (str s (apply str (repeat (- n l) " ")))
      :else s)))

(defn pad-l [s n]
  (let [s (str s) l (count s)]
    (if (< l n) (str (apply str (repeat (- n l) " ")) s) s)))

(defn fmt-bytes [b]
  (cond
    (nil? b) "-"
    (>= b 1073741824) (str (quot b 1048576) "M")
    (>= b 1048576) (str (quot b 1048576) "M")
    (>= b 1024) (str (quot b 1024) "K")
    :else (str b "B")))

(defn pct-color [p]
  (cond
    (>= p 80) C-RED
    (>= p 50) C-YELLOW
    :else C-GREEN))

(defn render-bar [pct width]
  (let [p (clamp pct 0 100)
        filled (quot (* p width) 100)
        empty (- width filled)]
    (str (pct-color p) (apply str (repeat filled "█"))
         C-MUTED (apply str (repeat empty "░")) RST)))

(defn render-spark [hist width]
  (let [xs (if (> (count hist) width) (subvec hist (- (count hist) width)) hist)
        pad (- width (count xs))]
    (str C-MUTED (apply str (repeat (max 0 pad) "·"))
         (apply str (map (fn [p]
                           (let [idx (clamp (quot (* (clamp p 0 100) 7) 100) 0 7)]
                             (str (pct-color p) (nth SPARKS idx))))
                         xs))
         RST)))

;; ── /proc samplers ──────────────────────────────────────────────────────

(defn ws-split [s] (vec (remove str/blank? (str/split (str/trim (str s)) " "))))

(defn sample-cpu []
  (try
    (let [lines (ec.io.files/read-lines "/proc/stat")]
      (into {}
            (keep (fn [l]
                    (when (str/starts-with? l "cpu")
                      (let [parts (ws-split l)
                            k (first parts)
                            nums (mapv #(or (to-int %) 0) (rest parts))
                            idle (+ (nth nums 3 0) (nth nums 4 0))
                            tot (reduce + 0 nums)]
                        [k [idle tot]])))
                  lines)))
    (catch e {})))

(defn cpu-pct [prev cur]
  (let [[i1 t1] (or prev [0 0])
        [i2 t2] (or cur [0 0])
        dt (- t2 t1)
        di (- i2 i1)]
    (if (<= dt 0) 0 (clamp (quot (* (- dt di) 100) dt) 0 100))))

(defn sample-mem []
  (try
    (let [m (into {} (keep (fn [l]
                             (when-let [[_ k v] (re-find #"^([^:]+):\s+(\d+)" l)]
                               [k (to-int v)]))
                           (ec.io.files/read-lines "/proc/meminfo")))
          tot (max 1 (get m "MemTotal" 1))
          avail (get m "MemAvailable" 0)
          cached (+ (get m "Buffers" 0) (get m "Cached" 0))
          used (- tot avail)
          st (get m "SwapTotal" 0)
          sf (get m "SwapFree" 0)]
      {:tot-mb (quot tot 1024)
       :used-mb (quot used 1024)
       :cache-mb (quot cached 1024)
       :pct (clamp (quot (* used 100) tot) 0 100)
       :swap-tot-mb (quot st 1024)
       :swap-used-mb (quot (- st sf) 1024)})
    (catch e {:tot-mb 0 :used-mb 0 :cache-mb 0 :pct 0 :swap-tot-mb 0 :swap-used-mb 0})))

(defn sample-net []
  (try
    (reduce
     (fn [[rx tx] l]
       (if (and (str/includes? l ":") (not (str/includes? l "lo:")))
         (let [after (str/trim (second (str/split l #":" 2)))
               cols (ws-split after)
               r (or (to-int (nth cols 0 "0")) 0)
               t (or (to-int (nth cols 8 "0")) 0)]
           [(+ rx r) (+ tx t)])
         [rx tx]))
     [0 0]
     (ec.io.files/read-lines "/proc/net/dev"))
    (catch e [0 0])))

(defn sample-procs [sort-by-key limit]
  (try
    (let [entries (filter #(re-find #"^\d+$" %) (ec.io.files/ls "/proc"))
          rows (keep (fn [ps]
                       (let [stat (read-trim (str "/proc/" ps "/stat"))]
                         (when stat
                           (let [i1 (str/index-of stat "(")
                                 i2 (str/last-index-of stat ")")]
                             (when (and i1 i2)
                               (let [comm (subs stat (inc i1) i2)
                                     f (ws-split (subs stat (+ i2 2)))
                                     state (nth f 0 "?")
                                     ppid (or (to-int (nth f 1 "0")) 0)
                                     utime (or (to-int (nth f 11 "0")) 0)
                                     stime (or (to-int (nth f 12 "0")) 0)
                                     rss-pages (or (to-int (nth f 21 "0")) 0)
                                     rss-kb (* rss-pages 4)
                                     cg-raw (or (read-trim (str "/proc/" ps "/cgroup")) "")
                                     cg-name (or (second (re-find #"/ecinit/([^/\s]+)" cg-raw)) "-")]
                                 {:pid (to-int ps) :ppid ppid :state state
                                  :cpu-ticks (+ utime stime) :rss-kb rss-kb
                                  :svc cg-name :comm comm}))))))
                     entries)
          sorted (case sort-by-key
                   :pid (sort-by :pid rows)
                   (reverse (sort-by :rss-kb rows)))]
      (vec (take limit sorted)))
    (catch e [])))

;; ── ecinit ctl.sock RPC ─────────────────────────────────────────────────

(defn ctl-rpc! [req]
  (try
    (if-let [fd (ec.unix/try-connect (ctl-sock))]
      (do
        (ec.unix/write fd (str (pr-str req) "\n"))
        (let [raw (loop [acc "" tries 0]
                    (if (>= tries 20)
                      acc
                      (let [ch (ec.unix/read fd 65536)]
                        (cond
                          (or (= ch :eof) (= ch :closed)) acc
                          (and (some? ch) (> (count (str ch)) 0))
                          (let [next (str acc ch)]
                            (if (str/includes? next "\n") next (recur next (inc tries))))
                          :else (do (ec.os/poll [fd] 10) (recur acc (inc tries)))))))]
          (ec.unix/close fd)
          (try (read-string raw) (catch e nil))))
      nil)
    (catch e nil)))

;; ── Box & frame rendering ───────────────────────────────────────────────

(defn box-top [title width color]
  (let [t (str " " title " ")
        rem (max 0 (- width (+ 3 (count t))))]
    (str color "╭─" BOLD t RST color (apply str (repeat rem "─")) "╮" RST)))

(defn box-bot [width color]
  (str color "╰" (apply str (repeat (max 0 (- width 2)) "─")) "╯" RST))

(defn box-row [content width color]
  (str color "│" RST " " content (str ESC (+ width 0) "G") color "│" RST))

(defn render-frame [st]
  (let [w (max 76 (min 140 (:cols st 100)))
        h (max 22 (:rows st 32))
        inner (- w 4)
        host (or (read-trim "/proc/sys/kernel/hostname") "ecinit")
        loadavg (or (first (ws-split (or (read-trim "/proc/loadavg") "0 0 0"))) "0.00")
        up-sec (or (some-> (read-trim "/proc/uptime") ws-split first (str/split ".") first to-int) 0)
        cpu-tot (:cpu-tot st 0)
        cores (:cores st [])
        mem (:mem st)
        ec-data (:ec-data st)
        svcs (vec (:services ec-data))
        sel (clamp (:sel st 0) 0 (max 0 (dec (count svcs))))
        procs (:procs st [])
        bar-w (max 12 (min 30 (quot inner 3)))
        spark-w (max 16 (min 44 (- inner bar-w 18)))
        lines
        (concat
         ;; Header
         [(str C-VIOLET BOLD " ✦ ectop" RST
               C-MUTED " │ " RST C-TEXT BOLD host RST
               C-MUTED " │ load " RST C-CYAN loadavg RST
               C-MUTED " │ up " RST (quot up-sec 60) "m" (mod up-sec 60) "s"
               C-MUTED " │ pid1=" RST (if (:pid1 ec-data) (str C-GREEN "ecinit" RST) (str C-YELLOW "subreaper" RST))
               C-MUTED " │ tx=#" RST C-VIOLET (or (:tx ec-data) 0) RST)]
         ;; CPU box
         [(box-top (str "CPU " cpu-tot "%") w C-CYAN)
          (box-row (str C-TEXT "Total " (pad-l (str cpu-tot "%") 4) " "
                        (render-bar cpu-tot bar-w) "  "
                        (render-spark (:cpu-hist st []) spark-w))
                   w C-CYAN)
          (box-row (str/join "   "
                             (map-indexed
                              (fn [i p]
                                (str C-MUTED "C" i ":" RST (pct-color p) (pad-l (str p "%") 3) RST " "
                                     (render-bar p 10)))
                              (take 4 cores)))
                   w C-CYAN)
          (box-bot w C-CYAN)]
         ;; Memory & Net box
         [(box-top "MEMORY & NETWORK" w C-VIOLET)
          (box-row (str C-TEXT "RAM   " (pad-l (str (:pct mem) "%") 4) " "
                        (render-bar (:pct mem) bar-w) "  "
                        C-TEXT (:used-mb mem) "/" (:tot-mb mem) " MiB" RST
                        C-MUTED " (cache " (:cache-mb mem) "M)" RST
                        "   " C-GREEN "▼" (:rx-kbs st 0) "K/s " C-CYAN "▲" (:tx-kbs st 0) "K/s" RST)
                   w C-VIOLET)
          (box-bot w C-VIOLET)]
         ;; ecinit Services box
         [(box-top (str "ecinit SERVICES (" (count svcs) ")  [j/k select · r restart · s stop/start]") w C-GREEN)
          (box-row (str C-MUTED (pad-r "SERVICE" 16) (pad-r "STATUS" 10) (pad-r "PID" 8)
                        (pad-r "CGROUP RAM" 14) (pad-r "PIDS" 7) (pad-r "UP" 7) "RESTARTS" RST)
                   w C-GREEN)]
         (map-indexed
          (fn [idx [n s]]
            (let [selected? (= idx sel)
                  st-kw (:status s)
                  badge (case st-kw
                          :running (str C-GREEN "● run" RST)
                          :in-vm (str C-VIOLET "✦ vm " RST)
                          :done (str C-CYAN "✓ ok " RST)
                          :backoff (str C-YELLOW "↻ rty" RST)
                          (str C-RED "○ off" RST))
                  cg (:cgroup s {})
                  ram (if (:mem-bytes cg) (str (fmt-bytes (:mem-bytes cg)) "/" (or (:mem-max cg) "max")) "-")
                  pids (if (:pids cg) (str (:pids cg)) "-")
                  up (if (:up-ms s) (str (quot (:up-ms s) 1000) "s") "-")
                  row (str (if selected? BG-SEL "")
                           (if selected? C-TEXT C-TEXT) (pad-r n 16)
                           badge (if selected? BG-SEL "") "     "
                           (pad-r (or (:pid s) (if (:in-vm s) "in-vm" "-")) 8)
                           (pad-r ram 14)
                           (pad-r pids 7)
                           (pad-r up 7)
                           (:restarts s)
                           (if selected? RST ""))]
              (box-row row w C-GREEN)))
          (take (max 4 (min 10 (count svcs))) svcs))
         [(box-bot w C-GREEN)]
         ;; Processes box
         (let [avail-proc-rows (max 3 (- h (+ 16 (min 10 (count svcs)))))]
           (concat
            [(box-top (str "PROCESSES [sort:" (name (:sort st :mem)) " · m mem · p pid · q quit]") w C-MUTED)
             (box-row (str C-MUTED (pad-r "PID" 7) (pad-r "S" 3) (pad-r "RSS" 8)
                           (pad-r "SERVICE" 15) "COMMAND" RST)
                      w C-MUTED)]
            (map (fn [pr]
                   (box-row (str C-CYAN (pad-r (:pid pr) 7) RST
                                 (pad-r (:state pr) 3)
                                 C-YELLOW (pad-r (fmt-bytes (* (:rss-kb pr) 1024)) 8) RST
                                 C-VIOLET (pad-r (:svc pr) 15) RST
                                 C-TEXT (pad-r (:comm pr) (max 10 (- inner 35))) RST)
                            w C-MUTED))
                 (take avail-proc-rows procs))
            [(box-bot w C-MUTED)]))
         ;; Footer toast
         [(str " " C-MUTED (or (:toast st) "Ready. Pure Enchant TUI (0 crates, 0 ncurses).") RST)])]
    (str ESC "H" (str/join "\u001b[K\r\n" lines) "\u001b[J")))

(defn handle-key [st k]
  (let [svcs (vec (:services (:ec-data st)))
        cnt (count svcs)
        sel (clamp (:sel st 0) 0 (max 0 (dec cnt)))
        sel-name (when (> cnt 0) (first (nth svcs sel)))
        sel-status (when (> cnt 0) (:status (second (nth svcs sel))))]
    (cond
      (or (= k "q") (= k "Q") (= k "\u0003")) (assoc st :quit true)
      (or (= k "j") (= k "\u001b[B")) (assoc st :sel (min (max 0 (dec cnt)) (inc sel)))
      (or (= k "k") (= k "\u001b[A")) (assoc st :sel (max 0 (dec sel)))
      (= k "m") (assoc st :sort :mem :toast "Sorted processes by RSS memory")
      (= k "p") (assoc st :sort :pid :toast "Sorted processes by PID")
      (and (= k "r") sel-name)
      (let [r (ctl-rpc! {:op :restart :name sel-name})]
        (assoc st :toast (str "restart " sel-name " -> " (or (:msg r) (:error r) "sent"))))
      (and (= k "s") sel-name)
      (let [op (if (contains? #{:running :starting :backoff} sel-status) :stop :start)
            r (ctl-rpc! {:op op :name sel-name})]
        (assoc st :toast (str (name op) " " sel-name " -> " (or (:msg r) (:error r) "sent"))))
      :else st)))

(defn sample-state [st]
  (let [sz (ec.tty/size)
        c2 (sample-cpu)
        c1 (or (:prev-cpu st) c2)
        tot (cpu-pct (get c1 "cpu") (get c2 "cpu"))
        core-keys (sort (filter #(re-find #"^cpu\d+$" %) (keys c2)))
        cores (mapv #(cpu-pct (get c1 %) (get c2 %)) core-keys)
        hist (conj (:cpu-hist st []) tot)
        hist (if (> (count hist) 60) (subvec hist (- (count hist) 60)) hist)
        [rx2 tx2] (sample-net)
        [rx1 tx1] (or (:prev-net st) [rx2 tx2])
        ec-resp (ctl-rpc! {:op :status})
        ec-data (if (:ok ec-resp) (:data ec-resp) (:ec-data st {:services {}}))]
    (assoc st
           :cols (or (:cols sz) 100)
           :rows (or (:rows sz) 32)
           :prev-cpu c2
           :cpu-tot tot
           :cores cores
           :cpu-hist hist
           :mem (sample-mem)
           :prev-net [rx2 tx2]
           :rx-kbs (max 0 (quot (- rx2 rx1) 1024))
           :tx-kbs (max 0 (quot (- tx2 tx1) 1024))
           :ec-data ec-data
           :procs (sample-procs (:sort st :mem) 20))))

(defn main []
  (let [argv (ec.sys/argv)
        once? (some #(= % "--once") argv)]
    (if once?
      (let [st (-> {:sort :mem :sel 0 :cpu-hist []} sample-state)]
        (ec.tty/write (str (render-frame st) "\n")))
      (do
        (ec.tty/raw-enter)
        (ec.tty/write "\u001b[?1049h\u001b[?25l\u001b[2J")
        (try
          (loop [st (sample-state {:sort :mem :sel 0 :cpu-hist []})]
            (ec.tty/write (render-frame st))
            (let [ready (ec.os/poll [0] 600)
                  st (if (seq ready)
                       (let [raw (ec.tty/read 64)]
                         (if (and (some? raw) (not= raw :eof))
                           (handle-key st (str raw))
                           st))
                       st)]
              (when-not (:quit st)
                (recur (sample-state st)))))
          (finally
            (ec.tty/write "\u001b[?25h\u001b[?1049l\u001b[0m")
            (ec.tty/raw-exit)))))))
