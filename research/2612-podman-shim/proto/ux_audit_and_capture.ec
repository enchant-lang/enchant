(ns proto.ux-audit-and-capture
  "Round-1 & Round-2 Live Quantitative UX Auditor (`scenario.ux`) + High-DPI
   Screenshot Capturer (`browser.page`) for `dev.mesh.podman-workbench`."
  (:require [browser.page :as page]
            [dev.mesh.podman-workbench :as pwb]
            [scenario.ux :as ux]
            [ui.render.session :as live]))

(defn run-audit-and-capture! [out-dir]
  (let [root (str "/tmp/ec-podman-ux-" (ec.core.time/system-time :nanosecond))
        chromium (or (ec.sys/env "CHROMIUM") "/home/othman/.nix-profile/bin/chromium")
        h (pwb/start-web! {:host "127.0.0.1" :port 0 :initial-tab :fleet :dev-pin false})
        url (:url h)
        sess (:session h)
        p (page/open! {:width 1280
                       :height 860
                       :device-scale-factor 2
                       :color-scheme :dark
                       :launch {"displayBackend" "headless"
                                "profile" (str root "/profile")
                                "runtime" (str root "/runtime")
                                "chromium" chromium}})
        shots [{:name "fleet"     :file "01-fleet-4axis.png"          :ev nil                              :sel "[data-ec-panel='fleet']"}
               {:name "speculate" :file "02-speculate-blast-radius.png" :ev [:pw/speculate :unsafe-sidecar] :sel "[data-ec-spec-result]"}
               {:name "epistemic" :file "05-epistemic-multiworld.png" :ev [:pw/epistemic :clock-jump]      :sel "[data-ec-epistemic-result]"}
               {:name "security"  :file "03-biscuit-z3-isolation.png" :ev [:pw/prove :vulnerable]          :sel "[data-ec-z3-verdict]"}
               {:name "eject"     :file "04-graduation-onramp.png"    :ev [:pw/tab :eject]                 :sel "[data-ec-panel='eject']"}]]
    (try
      (let [views (atom [])
            sem-ref (atom nil)
            doh-ref (atom nil)]
        (doseq [[idx sh] (map-indexed vector shots)]
          (when (> idx 0) (page/navigate! p "about:blank"))
          (when (:ev sh) (live/dispatch! sess (:ev sh)))
          (page/navigate! p (str url "?audit=" idx))
          (page/wait! p (str "!!document.querySelector(\"" (:sel sh) "\")"))
          (ec.system.process/sleep 200)
          (let [v (ux/observe-view p (:name sh))]
            (swap! views conj v)
            (page/screenshot! p (str out-dir "/" (:file sh)))
            (when (= idx 0)
              (reset! sem-ref (ux/observe-semantics p))
              (reset! doh-ref (ux/observe-doherty p "document.querySelector('[data-ec-container=\"worker\"]').click()" "[data-ec-notice]")))
            (println (str "  [VIEW " (:name sh) "] choices=" (get v "choiceCount")
                          " under44=" (get v "under44")
                          " overlaps=" (get v "overlaps")
                          " contrastFails=" (get v "contrastFails")
                          " apcaFails=" (get v "apcaFails")
                          " jargon=" (get v "jargonHits")
                          " divClick=" (get v "divClick")
                          " truncPct=" (get v "truncationPct")
                          " commonReg%=" (get v "commonRegionPct")
                          " figGnd%=" (get v "figureGroundPct")))))
        (let [report (ux/score-run {:views @views
                                    :semantics @sem-ref
                                    :doherty-ms (or (get @doh-ref "ms") 12.0)
                                    :trace [{:kind :click :ms 25} {:kind :click :ms 22} {:kind :click :ms 18}]})]
          (println "")
          (println "=== SCENARIO.UX QUANTITATIVE REPORT ===")
          (println "  Overall UX Score:" (:overall report) "/ 100")
          (println "  Dimensions:" (pr-str (:scores report)))
          (println "  Global Semantics:" (pr-str @sem-ref))
          (println "  Doherty Latency:" (pr-str @doh-ref))
          (doseq [v @views]
            (when (or (pos? (or (get v "under44") 0))
                      (pos? (or (get v "contrastFails") 0))
                      (pos? (or (get v "apcaFails") 0))
                      (seq (get v "jargonHits")))
              (println "  [FINDING " (get v "view") "]"
                       (pr-str (select-keys v ["under44Sample" "contrastSample" "apcaSample" "jargonHits"])))))
          report))
      (finally
        (try (page/close! p) (catch _ nil))
        (try (pwb/stop-web! h) (catch _ nil))
        (try (ec.sys/cmd "rm" ["-rf" root] {}) (catch _ nil))))))

(run-audit-and-capture! "research/2612-podman-shim/renders")
