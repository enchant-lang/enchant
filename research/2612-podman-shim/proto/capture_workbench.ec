(ns proto.capture-workbench
  "Capture crisp 2x-DPR PNG screenshots of the live Pure-Enchant Moldable
   Podman Workbench (`dev.mesh.podman-workbench`) using Enchant's native
   `browser.page` namespace."
  (:require [browser.page :as page]
            [dev.mesh.podman-workbench :as pwb]
            [ui.render.session :as live]))

(defn capture-all! [out-dir]
  (let [root (str "/tmp/ec-podman-wb-browser-" (ec.core.time/system-time :nanosecond))
        chromium (or (ec.sys/env "CHROMIUM")
                     "/home/othman/.nix-profile/bin/chromium")
        h (pwb/start-web! {:host "127.0.0.1" :port 0 :initial-tab :fleet :dev-pin true})
        url (:url h)
        sess (:session h)
        p (page/open! {:width 1280
                       :height 840
                       :device-scale-factor 2
                       :color-scheme :dark
                       :launch {"displayBackend" "headless"
                                "profile" (str root "/profile")
                                "runtime" (str root "/runtime")
                                "chromium" chromium}})]
    (try
      ;; 1. Fleet & 4-Axis Inspector
      (page/navigate! p (str url "?shot=1"))
      (page/wait! p "!!document.querySelector('[data-ec-podman-wb]')")
      (ec.system.process/sleep 200)
      (page/screenshot! p (str out-dir "/01-fleet-4axis.png"))
      (println "  [SHOT] 01-fleet-4axis.png")

      ;; 2. Speculative Blast Radius
      (page/navigate! p "about:blank")
      (live/dispatch! sess [:pw/speculate :unsafe-sidecar])
      (page/navigate! p (str url "?shot=2"))
      (page/wait! p "!!document.querySelector('[data-ec-spec-result]')")
      (ec.system.process/sleep 200)
      (page/screenshot! p (str out-dir "/02-speculate-blast-radius.png"))
      (println "  [SHOT] 02-speculate-blast-radius.png")

      ;; 3. Biscuit Capability Gate & Live Z3 5.1.0 Formal Isolation Proof
      (page/navigate! p "about:blank")
      (live/dispatch! sess [:pw/prove :vulnerable])
      (page/navigate! p (str url "?shot=3"))
      (page/wait! p "!!document.querySelector('[data-ec-z3-verdict]')")
      (ec.system.process/sleep 200)
      (page/screenshot! p (str out-dir "/03-biscuit-z3-isolation.png"))
      (println "  [SHOT] 03-biscuit-z3-isolation.png")

      ;; 4. 4-Rung Graduation Studio
      (page/navigate! p "about:blank")
      (live/dispatch! sess [:pw/tab :eject])
      (page/navigate! p (str url "?shot=4"))
      (page/wait! p "!!document.querySelector('[data-ec-panel=\"eject\"]')")
      (ec.system.process/sleep 200)
      (page/screenshot! p (str out-dir "/04-graduation-onramp.png"))
      (println "  [SHOT] 04-graduation-onramp.png")

      ;; 5. Multi-World Epistemic Datalog (Zero-Write Clock Jump + $mesh Farm)
      (page/navigate! p "about:blank")
      (live/dispatch! sess [:pw/epistemic :clock-jump])
      (page/navigate! p (str url "?shot=5"))
      (page/wait! p "!!document.querySelector('[data-ec-epistemic-result]')")
      (ec.system.process/sleep 200)
      (page/screenshot! p (str out-dir "/05-epistemic-multiworld.png"))
      (println "  [SHOT] 05-epistemic-multiworld.png")
      :ok
      (finally
        (try (page/close! p) (catch _ nil))
        (try (pwb/stop-web! h) (catch _ nil))
        (try (ec.sys/cmd "rm" ["-rf" root] {}) (catch _ nil))))))

(capture-all! "research/2612-podman-shim/renders")
