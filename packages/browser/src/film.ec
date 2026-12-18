(ns browser.film
  (:require [browser.page :as page] [ec.data.json :as json]))

(defn action! [p term]
  (case (first term)
    :navigate (page/navigate! p (nth term 1))
    :click (page/click! p (nth term 1))
    :hover (page/hover! p (nth term 1))
    :key (page/key! p (nth term 1))
    :fill (page/fill! p (nth term 1) (nth term 2))
    :select (page/select! p (nth term 1) (nth term 2))
    :upload (page/upload! p (nth term 1) (nth term 2))
    :drag (page/drag! p (nth term 1) (nth term 2) (nth term 3 1500))
    :viewport (page/set-viewport! p (nth term 1) (nth term 2) (nth term 3 {}))
    :emulate-media (page/emulate-media! p (nth term 1))
    :eval (page/evaluate! p (nth term 1))
    :wait (page/wait! p (nth term 1))
    :pause (Process/sleep (nth term 1))
    (throw (ex-info "Unsupported native browser film action" {:term term}))))

(defn world
  "Scenario Runner world for an already-owned native page and one actor.
   Every step retains a real PNG and the last real click position. Claims
   receive (page, ctx); false claims remain refuted. Close the page in finally."
  [p actor directory]
  (let [index (atom 0)]
    {:kind :browser :open (fn [_] p)
     :step! (fn [_ event]
       (let [who (nth event 1) term (nth event 2)]
       (when (not= who actor) (throw (ex-info "No native page for this actor" {})))
       (action! p term) :ok))
     :claim! (fn [_ _ claim ctx] (claim p ctx))
     :observe (fn [_ _ lens] (lens p))
     :liveness (fn [_] nil)
     :basis (fn [_]
       (let [i (swap! index inc) path (str directory "/frame-" i ".png")]
         (page/screenshot! p path)
         {:frame path :gesture (last @(:gestures p))}))
     :close! (fn [_] {})
     :views-fn (fn [basis _] basis)}))

(defn owned-world
  "Lazy single-actor browser world for scenario.demo. Opens when the scenario
   starts; closes on completion and via :dispose! after any failed action.
   opts are browser.page/open! options; directory receives actual PNGs.
   Missing profile/runtime paths use owned short temporary directories."
  [actor opts directory]
  (let [scratch (str "/tmp/bl-demo-page-" (ec.system/unique-id (list :positive)))
        opts (assoc opts :launch (merge {"profile" (str scratch "/profile")
                                        "runtime" (str scratch "/runtime")} (:launch opts)))
        owned (atom nil)
        delegate (atom nil)
        dispose (fn []
                  (try (when @owned (page/close! @owned))
                       (finally (reset! owned nil) (File/rm_rf! scratch))))]
    {:kind :browser
     :open (fn [_]
             (when @owned (throw (ex-info "Browser world is already open" {})))
             (let [p (page/open! opts)]
               (reset! owned p)
               (reset! delegate (world p actor directory))
               p))
     :step! (fn [p event] ((:step! @delegate) p event))
     :claim! (fn [p who claim ctx] ((:claim! @delegate) p who claim ctx))
     :observe (fn [p who lens] ((:observe @delegate) p who lens))
     :liveness (fn [_] nil)
     :basis (fn [p] ((:basis @delegate) p))
     :views-fn (fn [basis _] basis)
     :close! (fn [_] (dispose) {})
     :dispose! dispose}))

(defn multi-world
  "Scenario Runner world over a map of already-owned native pages `{actor page}`
   with arbitrary heterogeneous viewports (e.g., mobile phone + desktop split).
   Pass optional `{:screenshots? true}` to capture a PNG per step into `directory`."
  ([pages directory] (multi-world pages directory {}))
  ([pages directory opts]
   (let [index (atom 0)
         active (atom (first (keys pages)))
         shots? (get opts :screenshots? false)
         page-for (fn [who]
                    (or (get pages who)
                        (throw (ex-info "No native page for actor" {:actor who}))))]
     {:kind :browser
      :open (fn [_] pages)
      :step! (fn [_ event]
               (let [who (nth event 1) term (nth event 2) p (page-for who)]
                 (reset! active who)
                 (action! p term)
                 :ok))
      :claim! (fn [_ who claim ctx]
                (reset! active who)
                (claim (page-for who) ctx))
      :observe (fn [_ who lens]
                 (reset! active who)
                 (lens (page-for who)))
      :liveness (fn [_] [])
      :basis (fn [_]
               (if shots?
                 (let [i (swap! index inc)
                       who @active
                       path (str directory "/" (name who) "-frame-" i ".png")]
                   (page/screenshot! (page-for who) path)
                   {:actor who :frame path :gesture (last @(:gestures (page-for who)))})
                 {:actor @active}))
      :close! (fn [_] {})
      :views-fn (fn [basis _] basis)})))

(defn owned-worlds
  "Independent native pages for several actors. Continuously records each
   page from :open through :close!, including waits and other actors' actions.
   Reference PNGs remain separate evidence. The aligned horizontal video is
   derived only from native frame streams, never from reference screenshots.
   actors is an ordered vector of [actor page-options]; opts accepts :ffmpeg,
   :fps and :cursor? (default true). :compose-preset selects the offline x264
   speed/size tradeoff (default veryfast), without changing source recordings.
   :compose-on-dispose? false defers mosaics after an abort while retaining raw
   tracks/clocks. :compose-on-close? false also defers the normal full-width
   mosaic for consumers supplying their own final composition; raw tracks and
   clocks are complete, and the receipt explicitly reports a deferred source.
   Both flags default true. :capture-hidden? false omits reference PNGs for
   documents actually reporting a non-visible state and records :visibility
   per actor. Their frame is nil, never a substituted old screenshot. Native
   streams keep recording; an inactive target may supply no new paint frames.
   The default retains every-page reference capture. All ports stay owned."
  [actors directory opts]
  (when (and (contains? opts :compose-on-close?)
             (not (contains? #{true false} (:compose-on-close? opts))))
    (throw (ex-info "compose-on-close? must be an explicit boolean" {})))
  (when (and (contains? opts :capture-hidden?)
             (not (contains? #{true false} (:capture-hidden? opts))))
    (throw (ex-info "capture-hidden? must be an explicit boolean" {})))
  (when (or (empty? actors) (not= (count actors) (count (set (map first actors))))
            (not (apply = (map #(get-in % [1 :height] 900) actors))))
    (throw (ex-info "Recorded actors require unique names and equal viewport heights" {})))
  (let [owned (atom {}) starts (atom {}) epoch (atom nil) active (atom (first (first actors)))
        index (atom 0) last-basis (atom {}) finished (atom false)
        scratch (str "/tmp/bl-multiscreen-" (ec.system/unique-id (list :positive)))
        root (Path/expand directory)
        movie (str root "/continuous.mp4")
        clock (fn [] (ec.core.time/monotonic-time :millisecond))
        ffmpeg (or (:ffmpeg opts) (System/find_executable "ffmpeg"))
        release (fn []
                  (doseq [[_ p] @owned] (try (page/close! p) (catch _ nil)))
                  (reset! owned {}) (File/rm_rf! scratch))
        finish (fn [compose?]
                 (when (and (not @finished) @epoch)
                   (reset! finished true)
                   (let [recordings (mapv (fn [[actor _]] (assoc (page/stop-recording! (get @owned actor))
                                                               :actor actor :trim (get @starts actor))) actors)
                         receipt {:kind :native-screencast :layout :horizontal :source (when compose? movie)
                                  :composition (if compose? :requested :deferred)
                                  :actors (mapv first actors) :recordings recordings}
                         _ (File/write! (str root "/recordings.json") (json/encode receipt))
                         _ (release)
                         inputs (mapcat (fn [r] ["-threads" "2" "-ss" (str (:trim r)) "-i" (get r "path")]) recordings)
                         filters (str (apply str (map-indexed (fn [i _]
                                       (str "[" i ":v]setpts=PTS-STARTPTS[v" i "];")) actors))
                                      (apply str (map-indexed (fn [i _] (str "[v" i "]")) actors))
                                      (if (= 1 (count actors)) "null[out]"
                                          (str "hstack=inputs=" (count actors) ":shortest=1[out]")))
                         result (when compose? (System/cmd ffmpeg (to-list (concat ["-hide_banner" "-loglevel" "error" "-nostdin" "-n"] inputs
                                  ["-filter_complex" filters "-map" "[out]" "-an" "-threads" "4" "-c:v" "libx264"
                                   "-preset" (get opts :compose-preset "veryfast") "-crf" "18" "-pix_fmt" "yuv420p" "-movflags" "+faststart" movie]))))]
                     (when (and compose? (not= 0 (elem result 1)))
                       (throw (ex-info "Native multiscreen composition failed" {:diagnostic (elem result 0)})))
                     (when compose?
                       (File/write! (str root "/recordings.json")
                                    (json/encode (assoc receipt :composition :complete))))
                     :ok)))]
    {:kind :browser
     :open (fn [_]
             (when (seq @owned) (throw (ex-info "Browser world already open" {})))
             (try
               (doseq [[actor options] actors]
                 (let [options (assoc options :launch (merge {"profile" (str scratch "/" (name actor) "/profile")
                                                             "runtime" (str scratch "/" (name actor) "/runtime")} (:launch options)))
                       p (page/open! options)]
                   (swap! owned assoc actor p)
                   (when (get options :cursor? (get opts :cursor? true)) (page/show-cursor! p))
                   (let [recorded (page/record! p (str root "/" (name actor) ".mp4") opts)]
                     (when (and (contains? opts :paint-before-record?)
                                (not= (:paint-before-record? opts) (get recorded "paintBeforeRecord")))
                       (throw (ex-info "Recorder did not confirm the requested paint barrier" {:actor actor}))))))
               (reset! epoch (clock))
               (doseq [[actor _] actors]
                 ;; Capture each recorder's age at the common world epoch.
                 (swap! starts assoc actor (- (get (page/recording (get @owned actor)) "at")
                                              (/ (- (clock) @epoch) 1000.0))))
               @owned
               (catch error (release) (throw error))))
     :step! (fn [_ event]
              (let [who (nth event 1) p (get @owned who)]
                (when-not p (throw (ex-info "No native page for actor" {:actor who})))
                (reset! active who) (action! p (nth event 2)) :ok))
     :claim! (fn [_ who claim ctx] (reset! active who) (claim (get @owned who) ctx))
     :observe (fn [_ who lens] (reset! active who) (lens (get @owned who)))
     :liveness (fn [_] nil)
     :basis (fn [_]
              (let [i (swap! index inc)
                    visible-only? (= false (get opts :capture-hidden? true))
                    visibility (when visible-only?
                                 (into {} (map (fn [[actor _]]
                                   [actor (page/evaluate! (get @owned actor) "document.visibilityState")]) actors)))
                    frames (into {} (map (fn [[actor _]]
                             [actor (when (or (not visible-only?) (= "visible" (get visibility actor)))
                                      (page/screenshot! (get @owned actor) (str root "/" (name actor) "-reference-" i ".png")))]) actors))
                    basis (cond-> {:frame (get frames @active) :frames frames
                                   :video {:source movie :at (/ (- (clock) @epoch) 1000.0)
                                           :kind :native-screencast :actors (mapv first actors)}}
                            visible-only? (assoc :visibility visibility))]
                (reset! last-basis basis) basis))
     :close! (fn [_] (try (finish (get opts :compose-on-close? true)) @last-basis (finally (release))))
     :views-fn (fn [basis actor] (assoc basis :frame (get-in basis [:frames actor])))
     :dispose! (fn [] (try (finish (get opts :compose-on-dispose? true)) (finally (release))))}))
