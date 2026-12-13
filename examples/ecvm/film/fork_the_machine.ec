; fork_the_machine.bl — "Fork the machine", the ecvm showcase as a filmed, provable scenario.
;
;   bl test -p ~/projects/beam-lisp/runtime/browser-port/bl -p examples/ecvm/film \
;     examples/ecvm/film/fork_the_machine.ec
;   BL_DEMO_EXPORT=1  also render MP4 + subtitles + chapters into demos/fork-the-machine/film
;
; The fleet (ecvm-fleet.ec) runs as its own process on FLEET_PORT; the fixture
; starts it if it is not up, and clears it before the take.

(ns film.fork-the-machine
  (:require [scenario :as s] [scenario.demo :as demo] [browser.film :as bf] [browser.page :as page]
            [narration :as voice]))

(def root (Path/expand "."))
(def port (or (System/get_env "FLEET_PORT") "18899"))
(defn- at [path] (str "http://127.0.0.1:" port path))
(defn- out [id] (str root "/demos/" id))

(defn- fleet-up? []
  (= 0 (elem (System/cmd "curl" (list "-sf" "-o" "/dev/null" (at "/api/fleet"))) 1)))

(defn- start-fleet! []
  (when-not (fleet-up?)
    (System/cmd "bash" (list "-c" (str "TTL=1800 PORT=" port " nohup /tmp/ecvm/start_fleet.sh > /tmp/ecvm/fleet-film.log 2>&1 &")))
    (loop [i 0] (when (and (< i 60) (not (fleet-up?))) (Process/sleep 500) (recur (inc i)))))
  ;; Warm-up: the first VM after a fleet start pays for cold caches. Run one
  ;; and throw it away, so the film shows the steady state.
  (System/cmd "curl" (list "-sf" "-X" "POST" "-d" "{\"cmd\":\"true\",\"n\":2}" (at "/api/run")))
  (Process/sleep 3000)
  (System/cmd "curl" (list "-sf" "-X" "POST" "-d" "{}" (at "/api/clear")))
  (Process/sleep 2000))

(def ^:private rt (str (System/get_env "HOME") "/.local/share/bl-browser/runtime-wayland/bin/"))
(def ^:private port-bin (or (System/get_env "BL_BROWSER_PORT")
                            (str (System/get_env "HOME") "/projects/beam-lisp/runtime/browser-port/target/release/bl-browser-port")))
(defn- page-opts [w] {:executable port-bin :width w :height 900
                      :launch {"chromium" (str rt "chromium") "compositor" (str rt "sway") "vnc" (str rt "wayvnc") "width" w "height" 1000}})
(defn- world [actors]
  (fn [context] (bf/owned-worlds (mapv (fn [[a wd]] [a (page-opts wd)]) actors) (:frames context) {:fps 24})))

(defn- film [id title actors]
  {:title title :world (world actors) :output (out id)
   :with-fixture (fn [f] (File/rm_rf! (out id)) (start-fleet!) (f))})

(defn- quiet [text]
  (let [secs (max 3.0 (+ 1.4 (* 0.065 (count text)))) f (str root "/.local/demo-audio/" (ec.io.crypto/term-hash text) ".wav")]
    (when-not (File/exists? f)
      (File/mkdir_p! (Path/dirname f))
      (System/cmd "python3" (list "-c" "import wave,sys; w=wave.open(sys.argv[1],'wb'); w.setparams((1,2,48000,0,'NONE','not compressed')); w.writeframes(b'\\0\\0'*int(48000*float(sys.argv[2]))); w.close()" f (str secs))))
    f))

;; A real voice only when rendering, and only when ElevenLabs is reachable.
(defn- audio [say]
  (if (and (= "1" (System/get_env "BL_DEMO_EXPORT")) (voice/available?))
    (try (voice/narrate! say (str root "/.local/demo-voice")) (catch e (quiet say)))
    (quiet say)))

;; :say stays within two subtitle lines (about 130 characters)
(defn- scene [id title say & events]
  (apply demo/scene id {:title title :say say :capture :video :audio (audio say)} events))
(defn- sees [js msg] (s/sees :viewer (fn [p _] (= true (page/evaluate! p js))) msg))
(defn- wait [js] (s/does :viewer [:wait js]))
(defn- act [& step] (s/does :viewer (vec step)))

(def gen0 ".grid[data-gen='0'] .tile")
(defn- child [n] (str ".grid[data-gen='1'] .tile:nth-child(" n ")"))
(defn- tiles-js [sel pred] (str "[...document.querySelectorAll(\"" sel "\")].filter(t=>" pred ").length"))

(demo/defdemo fork-the-machine
  (film "fork-the-machine" "Fork the machine" [[:viewer 1440]])
  (s/scenario "Fork the machine" {:viewer {}}
    [(act :navigate (at "/"))
     (wait "document.body.dataset.live==='1' && +document.body.dataset.pool>=40")

     (scene :one "A machine per command"
       "This is ecvm, a hypervisor written in Enchant. Every command you run gets its own virtual machine."
       (act :fill "#cmd" "echo parent-state > /tmp/state; uname -r; git --version")
       (act :pause 600)
       (act :click "#run")
       (wait (str (tiles-js gen0 "t.dataset.status==='ok'") ">=1"))
       (act :pause 1500)
       (sees (str (tiles-js gen0 "t.dataset.status==='ok' && t.textContent.includes('git version')") "===1")
             "the command ran in its own VM and answered"))

     (scene :sixteen "Sixteen at once"
       "Sixteen commands, sixteen fresh machines. Each one is restored from a snapshot in a few milliseconds."
       (act :click ".seg button[data-n='16']")
       (act :fill "#cmd" "cat /proc/uptime; ls /nix/store | wc -l")
       (act :click "#run")
       (wait (str (tiles-js gen0 "t.dataset.status==='ok'") ">=17"))
       (act :pause 2500)
       (sees (str (tiles-js gen0 "t.dataset.status==='ok'") ">=17") "seventeen machines answered"))

     (scene :fork "Fork a live machine"
       "Pick a running machine and fork it: thirty-two copies carry on from exactly where it was, sharing its memory."
       (act :click (str gen0 ":first-child"))
       (wait "+document.body.dataset.pool>=32")
       (act :pause 800)
       (act :click "#fork")
       (wait (str (tiles-js ".grid[data-gen='1'] .tile" "t.dataset.status==='ok'") ">=32"))
       (act :pause 2500)
       (sees (str (tiles-js ".grid[data-gen='1'] .tile" "t.textContent.includes('parent-state')") ">=32")
             "every copy remembers what its parent wrote"))

     (scene :break "Break three copies"
       "One copy deletes its own system, one runs a fork bomb, one panics its kernel. Only they are hurt."
       (act :click (child 1)) (act :click "#b-rm") (act :pause 700)
       (act :click (child 2)) (act :click "#b-bomb") (act :pause 700)
       (act :click (child 3)) (act :click "#b-panic")
       (wait (str "['crashed','stopped'].includes(document.querySelector(\"" (child 3) "\").dataset.state)"))
       (wait (str "document.querySelector(\"" (child 1) "\").dataset.status==='failed'"))
       (act :pause 2000)
       (sees (str "['crashed','stopped'].includes(document.querySelector(\"" (child 3) "\").dataset.state)")
             "the panicked copy is gone")
       (sees (str "document.querySelector(\"" (child 1) "\").dataset.status==='failed'")
             "the copy that deleted its system can no longer run a shell"))

     (scene :siblings "The others keep going"
       "Its siblings keep answering as if nothing happened, and the host never noticed."
       (act :click (child 4))
       (act :fill "#exec" "echo still here: $(cat /tmp/state)")
       (act :click "#exec-go")
       (wait (str "document.querySelector(\"" (child 4) "\").textContent.includes('still here')"))
       (act :pause 1800)
       (sees (str "document.querySelector(\"" (child 4) "\").textContent.includes('still here: parent-state')")
             "a sibling still answers, with its state intact"))

     (scene :jail "The hypervisor is jailed too"
       "Even the hypervisor process is locked in: it has no network and cannot start programs."
       (act :click "#selftest")
       (wait "document.getElementById('journal').textContent.includes('socket denied')")
       (act :pause 2200)
       (sees "document.getElementById('journal').textContent.includes('socket denied') && document.getElementById('journal').textContent.includes('spawn denied')"
             "opening a socket and spawning a program were both refused"))

     (scene :keep "Keep the one you like"
       "Keep the copy you like. New machines now start from it, with everything it already had."
       (act :click "#keep")
       (act :pause 900)
       (act :click ".seg button[data-n='1']")
       (act :fill "#cmd" "echo new machine sees: $(cat /tmp/state)")
       (act :click "#run")
       (wait (str (tiles-js gen0 "t.textContent.includes('new machine sees: parent-state')") ">=1"))
       (act :pause 2500)
       (sees (str (tiles-js gen0 "t.textContent.includes('new machine sees: parent-state')") ">=1")
             "a brand-new machine starts from the kept copy"))]))
