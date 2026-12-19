(ns proto.produce-vision-video
  "Produces a smooth, bird's-eye-view HD 1280x720 H.264 MP4 vision video
   (`.local/videos/enchant-podman-vision.mp4`, gitignored) showcasing Enchant x Podman
   with simple plain-English copy for an audience new to Enchant.

   Driven 100% by Pure Enchant + `browser.page` (real headless Chromium DOM
   rendering of live `dev.mesh.podman-workbench`) + `ffmpeg` smooth crossfades."
  (:require [browser.page :as page]
            [clojure.string :as str]
            [dev.mesh.podman-workbench :as pwb]
            [ui.render.session :as live]))

(defn- title-card-html [eyebrow headline subline badge]
  (str
    "<!doctype html><html><head><meta charset='utf-8'><style>"
    "html,body{margin:0;padding:0;width:1280px;height:720px;overflow:hidden;"
    "background:radial-gradient(ellipse 85% 65% at 50% 15%, oklch(28% 0.14 282), oklch(11% 0.016 264) 72%);"
    "color:oklch(97% 0.008 260);font-family:Inter,-apple-system,BlinkMacSystemFont,'Segoe UI',system-ui,sans-serif;"
    "display:flex;align-items:center;justify-content:center;}"
    ".card{max-width:960px;padding:56px 64px;border-radius:24px;background:oklch(16% 0.02 264 / 0.86);"
    "border:1px solid oklch(100% 0 0 / 0.14);box-shadow:0 24px 80px oklch(0% 0 0 / 0.55);"
    "display:flex;flex-direction:column;gap:22px;}"
    ".eyebrow{display:inline-flex;align-self:flex-start;padding:6px 14px;border-radius:999px;"
    "font:700 13px/1.2 ui-monospace,monospace;letter-spacing:0.08em;text-transform:uppercase;"
    "background:oklch(28% 0.11 282);color:oklch(89% 0.11 282);border:1px solid oklch(68% 0.18 282 / 0.55);}"
    "h1{margin:0;font-size:46px;font-weight:800;letter-spacing:-0.03em;line-height:1.12;}"
    "p{margin:0;font-size:21px;line-height:1.45;color:oklch(82% 0.015 260);max-width:60ch;}"
    ".badge{margin-top:8px;font:600 14px/1.3 ui-monospace,monospace;color:oklch(82% 0.16 156);}"
    "</style></head><body><div class='card'>"
    "<span class='eyebrow'>" eyebrow "</span>"
    "<h1>" headline "</h1>"
    "<p>" subline "</p>"
    "<div class='badge'>" badge "</div>"
    "</div></body></html>"))

(defn- inject-caption-js [step-tag caption-text]
  (str
    "(()=>{const old=document.getElementById('ec-video-caption');if(old)old.remove();"
    "const bar=document.createElement('div');bar.id='ec-video-caption';"
    "bar.style.cssText='position:fixed;left:24px;right:24px;bottom:16px;z-index:999999;"
    "padding:14px 20px;border-radius:14px;background:oklch(14% 0.024 264 / 0.94);"
    "border:1px solid oklch(72% 0.16 282 / 0.55);box-shadow:0 12px 36px rgba(0,0,0,0.65);"
    "display:flex;align-items:center;gap:14px;font-family:Inter,system-ui,sans-serif;';"
    "const tag=document.createElement('span');"
    "tag.textContent=" (ec.data.json/encode step-tag) ";"
    "tag.style.cssText='padding:5px 11px;border-radius:999px;background:oklch(44% 0.21 282);"
    "color:#fff;font:700 11.5px/1.2 ui-monospace,monospace;letter-spacing:0.06em;white-space:nowrap;';"
    "const txt=document.createElement('span');"
    "txt.textContent=" (ec.data.json/encode caption-text) ";"
    "txt.style.cssText='color:oklch(97% 0.008 260);font:600 15.5px/1.35 Inter,system-ui,sans-serif;';"
    "bar.appendChild(tag);bar.appendChild(txt);document.body.appendChild(bar);return true;})()"))

(defn produce-video! [out-mp4]
  (let [uid (ec.core.time/system-time :nanosecond)
        root (str "/tmp/ec-podman-video-" uid)
        frames-dir (str root "/frames")
        _ (ec.io.files/mkdir-p frames-dir)
        _ (ec.io.files/mkdir-p ".local/videos")
        chromium (or (ec.sys/env "CHROMIUM") "/home/othman/.nix-profile/bin/chromium")
        h (pwb/start-web! {:host "127.0.0.1" :port 0 :initial-tab :fleet :dev-pin false})
        url (:url h)
        sess (:session h)
        p (page/open! {:width 1280
                       :height 720
                       :device-scale-factor 1
                       :color-scheme :dark
                       :launch {"displayBackend" "headless"
                                "profile" (str root "/profile")
                                "runtime" (str root "/runtime")
                                "chromium" chromium}})
        beats (atom [])
        snap-card! (fn [idx dur eyebrow headline subline badge]
                     (let [html-path (str root "/card-" idx ".html")
                           png-path (str frames-dir "/beat-" idx ".png")]
                       (ec.io.files/write html-path (title-card-html eyebrow headline subline badge))
                       (page/navigate! p (str "file://" html-path))
                       (page/wait! p "!!document.querySelector('.card')")
                       (ec.system.process/sleep 150)
                       (page/screenshot! p png-path)
                       (swap! beats conj {:png png-path :dur dur})
                       (println (str "  [BEAT " idx "] card -> " headline))))
        snap-wb! (fn [idx dur ev sel step-tag caption]
                   (let [png-path (str frames-dir "/beat-" idx ".png")]
                     (page/navigate! p "about:blank")
                     (when ev (live/dispatch! sess ev))
                     (page/navigate! p (str url "?beat=" idx))
                     (page/wait! p (str "!!document.querySelector(\"" sel "\")"))
                     ;; Scale gently so full workbench + bottom caption stay crisp inside 1280x720
                     (page/evaluate! p "document.body.style.zoom='0.82';true")
                     (page/evaluate! p (inject-caption-js step-tag caption))
                     (ec.system.process/sleep 200)
                     (page/screenshot! p png-path)
                     (swap! beats conj {:png png-path :dur dur})
                     (println (str "  [BEAT " idx "] live -> " step-tag))))]
    (try
      ;; 1. Opening Title Card
      (snap-card! 1 3.6
                  "BIRD'S-EYE VISION · ENCHANT × PODMAN"
                  "What if your containers could see the future and prove their own security?"
                  "Keep every existing Podman command. Wrap it in Enchant to gain instant impact previews, honest offline health, mathematical security proofs, and a one-click path to a distributed supercomputer."
                  "100% Pure Enchant · Zero Rewrites Required")

      ;; 2. Live Fleet & 4-Axis Moldable Inspector
      (snap-wb! 2 4.2
                [:pw/act [:certify! "postgres"]]
                "[data-ec-panel='fleet']"
                "1 / 6 · UNIVERSAL 4-AXIS MAP"
                "Every container becomes a live 4-axis object: Structure, Downstream Impact, Time-Travel History, and Live Certainty — inspectable in Web, TUI, CLI, and AI agents.")

      ;; 3. Speculative Forward Blast Radius
      (snap-wb! 3 4.2
                [:pw/speculate :unsafe-sidecar]
                "[data-ec-spec-result]"
                "2 / 6 · PREVIEW BEFORE TOUCHING"
                "Before starting a container, Enchant runs a zero-write dry-run — blocking port clashes, memory overruns, root privilege escalation, and host socket leaks.")

      ;; 4. Honest Multi-World Epistemic Status
      (snap-wb! 4 4.2
                [:pw/epistemic :clock-jump]
                "[data-ec-epistemic-result]"
                "3 / 6 · NEVER LIE WHEN OFFLINE"
                "When a health check expires or Europe disconnects, Enchant marks ONLY that container Uncertain while healthy US servers stay green — stopping split-brain restarts.")

      ;; 5. Security Proofs: Vulnerable Attack Chain Found
      (snap-wb! 5 4.0
                [:pw/prove :vulnerable]
                "[data-ec-z3-verdict]"
                "4 / 6 · CRYPTOGRAPHIC TOKENS + MATH PROOFS"
                "Scoped Ed25519 tokens replace root socket access, while a live Z3 solver uncovers hidden multi-hop attack paths: ingress → api → worker → vault-db.")

      ;; 6. Security Proofs: Hardened Mathematical Proof
      (snap-wb! 6 3.6
                [:pw/prove :hardened]
                "[data-ec-z3-verdict]"
                "4 / 6 · PROVEN ISOLATED"
                "Remove the accidental network bridge and Z3 mathematically proves ZERO multi-hop paths can reach your secrets vault.")

      ;; 7. Self-Healing In-Place Restarts
      (snap-wb! 7 3.8
                [:pw/restart :podman/port-clash]
                "[data-ec-restart-log]"
                "5 / 6 · SELF-HEALING STARTUP"
                "Hit a busy port or missing volume mid-launch? Pause in place, heal that one container, and keep the rest of your stack running.")

      ;; 8. Supercomputer Path: Podman vs ecvm
      (snap-wb! 8 4.8
                [:pw/tab :eject]
                "[data-ec-panel='eject']"
                "6 / 6 · PODMAN TO DISTRIBUTED SUPERCOMPUTER"
                "Podman is the zero-friction on-ramp. One click graduates services into hardware ecvm microVMs and hot-swappable fibers — turning fleets into one supercomputer.")

      ;; 9. Closing Vision Card
      (snap-card! 9 3.6
                  "THE TAKEAWAY"
                  "Start with Podman today. Graduate to ecvm tomorrow."
                  "Pure-Enchant apps privilege ecvm microVMs and native fibers to build a distributed supercomputer — while ecpod brings Enchant's superpowers to every existing container stack right now."
                  "rig.podman · dev.mesh.podman-workbench · systools.podman (ecpod)")

      ;; Close Chromium and stop web server before encoding so ffmpeg has clean thread headroom
      (try (page/close! p) (catch _ nil))
      (try (pwb/stop-web! h) (catch _ nil))

      ;; Assemble smooth 30fps H.264 MP4 with 0.45s crossfades via ffmpeg!
      (let [bs @beats
            xf 0.45
            n (count bs)
            fmt2 (fn [x]
                   (let [r (int (+ 0.5 (* x 100.0)))
                         w (quot r 100)
                         f (rem r 100)]
                     (str w "." (if (< f 10) (str "0" f) (str f)))))
            inputs (vec (mapcat (fn [b] ["-framerate" "30" "-loop" "1" "-t" (fmt2 (:dur b)) "-i" (:png b)]) bs))
            scale-chains (mapv (fn [i]
                                 (str "[" i ":v]scale=1280:720:flags=lanczos,"
                                      "fps=30,format=yuv420p,settb=1/30,setpts=PTS-STARTPTS[v" i "]"))
                               (range n))
            xfade-info (loop [i 1
                              offset (- (:dur (first bs)) xf)
                              prev "v0"
                              chains []]
                         (if (>= i n)
                           {:chains chains :out prev}
                           (let [out-lbl (if (= i (dec n)) "vout" (str "xf" i))
                                 c (str "[" prev "][v" i "]xfade=transition=fade:duration=" (fmt2 xf)
                                        ":offset=" (fmt2 offset) "[" out-lbl "]")
                                 next-off (+ offset (- (:dur (nth bs i)) xf))]
                             (recur (inc i) next-off out-lbl (conj chains c)))))
            fcomplex (str/join ";" (concat scale-chains (:chains xfade-info)))
            ff-args (vec (concat ["-y" "-hide_banner" "-loglevel" "warning"
                                  "-threads" "4" "-filter_threads" "2" "-filter_complex_threads" "2"]
                                 inputs
                                 ["-filter_complex" fcomplex
                                  "-map" (str "[" (:out xfade-info) "]")
                                  "-c:v" "libx264"
                                  "-preset" "medium"
                                  "-crf" "19"
                                  "-pix_fmt" "yuv420p"
                                  "-movflags" "+faststart"
                                  out-mp4]))
            sh-quote (fn [s] (str "'" (str/replace (str s) "'" "'\\''") "'"))
            ff-cmd (str "ffmpeg " (str/join " " (map sh-quote ff-args)) " 2>&1")
            [out code] (ec.sys/cmd "/bin/sh" ["-c" ff-cmd] {})]
        (when (not= 0 code)
          (throw (ex-info "ffmpeg failed" {:code code :out out :fcomplex fcomplex})))
        ;; Extract 4 verification frames from the final encoded MP4
        (ec.sys/cmd "ffmpeg" ["-y" "-ss" "1.5" "-i" out-mp4 "-vframes" "1" ".local/videos/check_frame_intro.png"] {})
        (ec.sys/cmd "ffmpeg" ["-y" "-ss" "13.0" "-i" out-mp4 "-vframes" "1" ".local/videos/check_frame_epistemic.png"] {})
        (ec.sys/cmd "ffmpeg" ["-y" "-ss" "20.5" "-i" out-mp4 "-vframes" "1" ".local/videos/check_frame_z3.png"] {})
        (ec.sys/cmd "ffmpeg" ["-y" "-ss" "29.5" "-i" out-mp4 "-vframes" "1" ".local/videos/check_frame_eject.png"] {})
        (println (str "  [VIDEO] Encoded -> " out-mp4))
        {:ok true :path out-mp4 :beats n})
      (finally
        (try (page/close! p) (catch _ nil))
        (try (pwb/stop-web! h) (catch _ nil))
        (try (ec.sys/cmd "rm" ["-rf" root] {}) (catch _ nil))))))

(produce-video! ".local/videos/enchant-podman-vision.mp4")
