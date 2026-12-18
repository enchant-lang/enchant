(ns gaming.engine
  "Eidolon v0.3 Deterministic Multiverse Time-Cloning Engine (`datom.db.multiverse` + `ec.col`).

   Powers 'Echoes of Sunspire' with 100% deterministic 60 Hz simulation + Anti-Dead-Time logic:
   - Smooth 2D-on-3D movement, wall sliding, Dash, Wind-Slipstream Pads (`W`), and Echo Haste Aura (+35%)
   - Paired Sun-Portals (`O` <-> `Q`) teleporting BOTH Player and Golden Echoes
   - Timed Resonance Switches (`4`/`5`) holding charge for 135 ticks (2.25s) after release
   - Smart Leading-Idle Trim on Echo #1 (`:trim-idle?`) + `pop-last-echo!` (partial undo `Z`)
   - First-class `rewind-and-clone!`: O(Δ) multiverse rewind + Golden Echo promotion
   - Authoritative `verify-solution!` with SHA-256 receipt + dead-time telemetry!"
  (:require [datom.db.multiverse :as mv]
            [gaming.dsl :as dsl]))

(def fixed-dt (/ 1.0 60.0))

(def entity-schema [:x :z :vx :vz :dash-cd :dashing :active])

(defn now-us [] (ec.core.time/monotonic-time :microsecond))

(defn sha256-16 [data]
  (subs (ec.io.crypto/hex-encode
         (ec.io.crypto/sha256
          (ec.data.bytes/term-encode data)))
        0 16))

(defn active-by-pos
  "Index active placed entities in a multiverse world by `[x z]` coordinate."
  [mv]
  (let [by-id (:by-id @(:world/state mv))]
    (into {}
          (keep (fn [[_ m]]
                  (when (and (:kind m) (not= (:kind m) :removed) (:x m))
                    [[(:x m) (:z m)] m]))
                by-id))))

(defn tile-at [level ix iz]
  (let [w (:width level) h (:height level)]
    (if (and (>= ix 0) (< ix w) (>= iz 0) (< iz h))
      (nth (:tiles level) (+ (* iz w) ix))
      {:x ix :z iz :kind :void :ch " "})))

(defn trim-leading-idle
  "Anti-Dead-Time #1: Strip leading empty-input dead ticks from Echo #1 so it springs
   into action immediately on tick 0 instead of making the player wait."
  [tape]
  (let [trimmed (vec (drop-while empty? tape))]
    (if (seq trimmed) trimmed tape)))

(defn create-session
  "Boot a deterministic `datom.db.multiverse` session for a compiled `level`."
  [level]
  (let [[sx sz] (:spawn level)
        ents (vec (concat
                    [{:id :player :kind :player
                      :x (+ (double sx) 0.5) :z (+ (double sz) 0.5)
                      :vx 0.0 :vz 0.0 :yaw 0.0
                      :dash-cd 0 :dashing 0 :wind-boost 0 :portal-cd 0 :stamina 100.0
                      :has-key? false :alive? true :won? false :active 1}]
                    (mapv (fn [k] (assoc k :kind :key :collected? false :active 1 :vx 0.0 :vz 0.0 :dash-cd 0 :dashing 0))
                          (:keys level))
                    (mapv (fn [v] (assoc v :kind :vault :open? false :active 1 :vx 0.0 :vz 0.0 :dash-cd 0 :dashing 0))
                          (:vaults level))))
        mv-world (mv/create-world ents entity-schema :id)]
    {:level level
     :mv mv-world
     :state (atom {:tick 0
                   :current-tape []
                   :echo-tapes []
                   :echo-poses []
                   :active-channels #{}
                   :channel-timers {}  ;; {ch remaining-ticks} for Timed Resonance Switches!
                   :lasers []
                   :haste? false
                   :causal-log []
                   :trace []
                   :last-fp "init"})}))

(defn- solid-tile? [level by-id active-chans ix iz]
  (let [t (tile-at level ix iz)
        k (:kind t)]
    (cond
      (= k :wall)     true
      (= k :void)     true
      (= k :water)    true
      (= k :tree)     true
      (= k :lantern)  true
      (= k :sentinel) true
      (= k :bridge)
      (let [br (first (filter #(and (= (:x %) ix) (= (:z %) iz)) (:bridges level)))]
        (not (and br (contains? active-chans (:channel br)))))
      :else
      (let [gate (first (filter #(and (= (:x %) ix) (= (:z %) iz)) (:gates level)))
            vault (first (filter #(and (= (:x %) ix) (= (:z %) iz)) (:vaults level)))]
        (cond
          (and gate (not (contains? active-chans (:channel gate)))) true
          (and vault (not (:open? (get by-id (:id vault))))) true
          :else false)))))

(defn- apply-portal [level body]
  (let [pcd (max 0 (dec (or (:portal-cd body) 0)))]
    (if (or (> pcd 0) (< (count (:portals level)) 2))
      (assoc body :portal-cd pcd :teleported? false)
      (let [hit (first (filter (fn [pt]
                                 (let [px (+ (:x pt) 0.5) pz (+ (:z pt) 0.5)]
                                   (< (+ (* (- (:x body) px) (- (:x body) px))
                                         (* (- (:z body) pz) (- (:z body) pz)))
                                      0.22)))
                               (:portals level)))]
        (if-not hit
          (assoc body :portal-cd 0 :teleported? false)
          (let [dest (first (filter #(not= (:id %) (:id hit)) (:portals level)))]
            (if dest
              (assoc body
                     :x (+ (:x dest) 0.5)
                     :z (+ (:z dest) 0.5)
                     :portal-cd 32
                     :teleported? true)
              (assoc body :portal-cd 0 :teleported? false))))))))

(defn- move-body
  "Deterministic smooth motion + Dash + Wind-Slipstream boost + Echo Haste Aura + Sun-Portals."
  [level by-id active-chans body inputs speed-mult]
  (let [ins (if (set? inputs) inputs (set inputs))
        ix (+ (if (contains? ins :right) 1.0 0.0) (if (contains? ins :left) -1.0 0.0))
        iz (+ (if (contains? ins :down) 1.0 0.0) (if (contains? ins :up) -1.0 0.0))
        ilen (ec.math/sqrt (+ (* ix ix) (* iz iz)))
        dx (if (> ilen 0.01) (/ ix ilen) 0.0)
        dz (if (> ilen 0.01) (/ iz ilen) 0.0)
        yaw (if (> ilen 0.01) (ec.math/atan2 dz dx) (:yaw body))
        dcd0 (max 0 (dec (or (:dash-cd body) 0)))
        dsh0 (max 0 (dec (or (:dashing body) 0)))
        wb0  (max 0 (dec (or (:wind-boost body) 0)))
        ;; Check Wind-Slipstream Pad activation!
        on-wind? (some (fn [wp]
                         (let [wx (+ (:x wp) 0.5) wz (+ (:z wp) 0.5)]
                           (< (+ (* (- (:x body) wx) (- (:x body) wx))
                                 (* (- (:z body) wz) (- (:z body) wz)))
                              0.28)))
                       (:windpads level))
        wb1 (if on-wind? 16 wb0)
        stam0 (min 100.0 (+ (or (:stamina body) 100.0) 0.65))
        can-dash? (and (contains? ins :dash) (= dcd0 0) (>= stam0 35.0))
        dsh1 (if can-dash? 8 dsh0)
        dcd1 (if can-dash? 32 dcd0)
        stam1 (if can-dash? (- stam0 35.0) stam0)
        base-spd (cond
                   (> dsh1 0) 9.8
                   (> wb1 0)  9.2
                   :else      (* 4.6 speed-mult))
        ddx (if (and (or (> dsh1 0) (> wb1 0)) (<= ilen 0.01)) (ec.math/cos yaw) dx)
        ddz (if (and (or (> dsh1 0) (> wb1 0)) (<= ilen 0.01)) (ec.math/sin yaw) dz)
        vx (+ (* 0.55 (:vx body)) (* 0.45 (* ddx base-spd)))
        vz (+ (* 0.55 (:vz body)) (* 0.45 (* ddz base-spd)))
        vx (if (< (abs vx) 0.01) 0.0 vx)
        vz (if (< (abs vz) 0.01) 0.0 vz)
        r 0.28
        can-stand? (fn [cx cz]
                     (and (not (solid-tile? level by-id active-chans (int (ec.math/floor (- cx r))) (int (ec.math/floor (- cz r)))))
                          (not (solid-tile? level by-id active-chans (int (ec.math/floor (+ cx r))) (int (ec.math/floor (- cz r)))))
                          (not (solid-tile? level by-id active-chans (int (ec.math/floor (- cx r))) (int (ec.math/floor (+ cz r)))))
                          (not (solid-tile? level by-id active-chans (int (ec.math/floor (+ cx r))) (int (ec.math/floor (+ cz r)))))))
        nx-try (+ (:x body) (* vx fixed-dt))
        nx (if (can-stand? nx-try (:z body)) nx-try (:x body))
        nz-try (+ (:z body) (* vz fixed-dt))
        nz (if (can-stand? nx nz-try) nz-try (:z body))
        moved (assoc body :x nx :z nz :vx vx :vz vz :yaw yaw
                     :dash-cd dcd1 :dashing dsh1 :wind-boost wb1
                     :stamina stam1 :dashed? can-dash? :wind-hit? (boolean on-wind?))]
    (apply-portal level moved)))

(defn- cast-sentinel-laser
  "Deterministic 2D raycast from Sentinel Obelisk: stops at walls, closed gates,
   OR any Golden Eidolon Clone (refracting the beam into golden sparks!)."
  [level by-id active-chans echo-poses player sent tick]
  (let [ox (+ (:x sent) 0.5)
        oz (+ (:z sent) 0.5)
        [bx bz] (:dir sent)
        base-ang (ec.math/atan2 bz bx)
        ang (+ base-ang (* (:sweep-amp sent) (ec.math/sin (* (double tick) fixed-dt (:sweep-speed sent)))))
        dx (ec.math/cos ang)
        dz (ec.math/sin ang)
        max-r (double (:range sent))
        step-d 0.14]
    (loop [d 0.45]
      (if (>= d max-r)
        {:id (:id sent) :ox ox :oz oz :ex (+ ox (* dx max-r)) :ez (+ oz (* dz max-r))
         :hit :none :ang ang}
        (let [px (+ ox (* dx d))
              pz (+ oz (* dz d))
              ix (int (ec.math/floor px))
              iz (int (ec.math/floor pz))
              t (tile-at level ix iz)
              wall-hit? (or (= (:kind t) :wall)
                            (let [g (first (filter #(and (= (:x %) ix) (= (:z %) iz)) (:gates level)))]
                              (and g (not (contains? active-chans (:channel g))))))
              echo-hit (first (filter (fn [ep]
                                        (< (+ (* (- px (:x ep)) (- px (:x ep)))
                                              (* (- pz (:z ep)) (- pz (:z ep))))
                                           0.30))
                                      echo-poses))
              pl-hit? (< (+ (* (- px (:x player)) (- px (:x player)))
                            (* (- pz (:z player)) (- pz (:z player))))
                         0.15)]
          (cond
            wall-hit? {:id (:id sent) :ox ox :oz oz :ex px :ez pz :hit :wall :ang ang}
            echo-hit  {:id (:id sent) :ox ox :oz oz :ex px :ez pz :hit :echo :blocker (:id echo-hit) :ang ang}
            pl-hit?   {:id (:id sent) :ox ox :oz oz :ex px :ez pz :hit :player :ang ang}
            :else     (recur (+ d step-d))))))))

(defn- compute-channels-and-timers
  "Compute active switch channels + Timed Resonance Switch countdown timers."
  [level bodies prev-timers]
  (let [dec-timers (into {} (keep (fn [[ch rem]] (when (> rem 1) [ch (dec rem)])) prev-timers))
        timers-a   (atom dec-timers)
        chans-a    (atom (set (keys dec-timers)))]
    (doseq [sw (:switches level)]
      (let [sx (+ (:x sw) 0.5) sz (+ (:z sw) 0.5)
            pressed? (some (fn [b]
                             (< (+ (* (- (:x b) sx) (- (:x b) sx))
                                   (* (- (:z b) sz) (- (:z b) sz)))
                                0.36))
                           bodies)]
        (when pressed?
          (swap! chans-a conj (:channel sw))
          (when (pos? (or (:hold-ticks sw) 0))
            (swap! timers-a assoc (:channel sw) (:hold-ticks sw))))))
    [@chans-a @timers-a]))

(defn step!
  "Advance the deterministic Echoes of Sunspire world by 1 fixed tick (60 Hz)."
  [session input-set]
  (let [level (:level session)
        st-a  (:state session)
        st    @st-a
        tick  (:tick st)
        by-id (:by-id @(:world/state (:mv session)))
        p0    (get by-id :player)
        ins   (if (set? input-set) input-set (set input-set))
        ;; 1. Active channels + Timed Resonance Switch timers
        all-bodies (into [p0] (:echo-poses st))
        [active-chans timers0] (compute-channels-and-timers level all-bodies (:channel-timers st))
        ;; Anti-Dead-Time #3: Echo Haste Aura (+35% speed when near any Golden Echo!)
        haste? (boolean (some (fn [ep]
                                (< (+ (* (- (:x p0) (:x ep)) (- (:x p0) (:x ep)))
                                      (* (- (:z p0) (:z ep)) (- (:z p0) (:z ep))))
                                   4.41)) ;; radius 2.1 tiles
                              (:echo-poses st)))
        pl-mult (if haste? 1.35 1.0)
        ;; 2. Advance all spawned Golden Echoes (causally consistent Haste from earlier Echoes 0..idx-1!)
        echo-tapes (:echo-tapes st)
        prev-echoes (:echo-poses st)
        next-echoes
        (mapv (fn [idx ep]
                (let [tape (nth echo-tapes idx)
                      eins (if (< tick (count tape)) (nth tape tick) #{})
                      e-haste? (some (fn [other]
                                       (< (+ (* (- (:x ep) (:x other)) (- (:x ep) (:x other)))
                                             (* (- (:z ep) (:z other)) (- (:z ep) (:z other))))
                                          4.41))
                                     (subvec prev-echoes 0 idx))
                      emult (if e-haste? 1.35 1.0)]
                  (move-body level by-id active-chans ep eins emult)))
              (range (count prev-echoes))
              prev-echoes)
        ;; 3. Advance Player (with Haste Aura, Dash, Wind-Pads, Sun-Portals)
        p1 (if (and (:alive? p0) (not (:won? p0)))
             (move-body level by-id active-chans p0 ins pl-mult)
             p0)
        deltas (atom [])
        causal (atom [])
        _ (when (:teleported? p1)
            (swap! causal conj {:tick tick :kind :portal-warp :entity :player
                                :reason "Warped through Paired Sun-Portal"}))
        _ (when (:wind-hit? p1)
            (swap! causal conj {:tick tick :kind :wind-boost :entity :player
                                :reason "Launched by Wind-Slipstream Pad"}))
        ;; Recompute channels & timers after movement
        bodies1 (into [p1] next-echoes)
        [chans1 timers1] (compute-channels-and-timers level bodies1 timers0)
        _ (doseq [ch chans1]
            (when-not (contains? (:active-channels st) ch)
              (swap! causal conj {:tick tick :kind :switch-activated :channel ch
                                  :reason (str "Sun-Switch " ch " activated (powering linked gate/bridge)")})))
        ;; 4. Key pickup & Vault unlock (Player OR Echoes can grab key!)
        has-key0 (:has-key? p1)
        picked-key (atom nil)
        _ (doseq [k (:keys level)]
            (let [ke (get by-id (:id k))
                  kx (+ (:x k) 0.5) kz (+ (:z k) 0.5)]
              (when (and ke (not (:collected? ke))
                         (some (fn [b] (< (+ (* (- (:x b) kx) (- (:x b) kx))
                                             (* (- (:z b) kz) (- (:z b) kz))) 0.36))
                               bodies1))
                (reset! picked-key (:id k))
                (swap! deltas conj [(:id k) :collected? true true])
                (swap! deltas conj [(:id k) :active 0 true])
                (swap! causal conj {:tick tick :kind :key-collected :entity (:id k)
                                    :reason "Collected Floating Sun-Key"}))))
        has-key1 (or has-key0 (some? @picked-key))
        _ (when has-key1
            (doseq [v (:vaults level)]
              (let [ve (get by-id (:id v))
                    vx (+ (:x v) 0.5) vz (+ (:z v) 0.5)]
                (when (and ve (not (:open? ve))
                           (< (+ (* (- (:x p1) vx) (- (:x p1) vx))
                                 (* (- (:z p1) vz) (- (:z p1) vz))) 1.25))
                  (swap! deltas conj [(:id v) :open? true true])
                  (swap! causal conj {:tick tick :kind :vault-unlocked :entity (:id v)
                                      :reason "Sun-Key unlocked the Sanctuary Vault"})))))
        ;; 5. Sentinel Lasers (Golden Echoes refract & block beams!)
        lasers (mapv #(cast-sentinel-laser level by-id chans1 next-echoes p1 % tick)
                     (:sentinels level))
        hit-by-laser? (some #(= (:hit %) :player) lasers)
        blocked-by-echo? (some #(= (:hit %) :echo) lasers)
        _ (when blocked-by-echo?
            (swap! causal conj {:tick tick :kind :echo-blocked-laser
                                :reason "Golden Eidolon shielded player from Sentinel laser!"}))
        alive1 (not hit-by-laser?)
        _ (when hit-by-laser?
            (swap! causal conj {:tick tick :kind :laser-hit :entity :player
                                :reason "Struck by Sentinel Laser — press R to forge a Golden Shield Echo here!"}))
        ;; 6. Goal Sun-Core Victory
        [gx gz] (:goal level)
        near-goal? (and alive1
                        (< (+ (* (- (:x p1) (+ gx 0.5)) (- (:x p1) (+ gx 0.5)))
                              (* (- (:z p1) (+ gz 0.5)) (- (:z p1) (+ gz 0.5))))
                           0.38))
        won1 (or (:won? p1) near-goal?)
        _ (when (and near-goal? (not (:won? p1)))
            (swap! causal conj {:tick tick :kind :level-cleared :level (:id level)
                                :reason (str "Shattered the Sun-Core in " (inc tick) " ticks with " (count echo-tapes) " Echo(es)!")}))
        ;; Emit O(Δ) player deltas
        emit-if (fn [k v] (when (not= v (get p0 k)) (swap! deltas conj [:player k v true])))
        _ (do (emit-if :x (:x p1)) (emit-if :z (:z p1))
              (emit-if :vx (:vx p1)) (emit-if :vz (:vz p1))
              (emit-if :yaw (:yaw p1)) (emit-if :dash-cd (:dash-cd p1))
              (emit-if :dashing (:dashing p1)) (emit-if :wind-boost (:wind-boost p1))
              (emit-if :portal-cd (:portal-cd p1)) (emit-if :stamina (:stamina p1))
              (emit-if :has-key? has-key1) (emit-if :alive? alive1) (emit-if :won? won1))
        tx (mv/transact! (:mv session) @deltas)
        fp (sha256-16 [(:x p1) (:z p1) has-key1 won1 chans1 (mapv (juxt :x :z) next-echoes)])
        moving? (> (+ (* (:vx p1) (:vx p1)) (* (:vz p1) (:vz p1))) 0.08)]
    (swap! st-a (fn [s]
                  (-> s
                      (assoc :tick (inc tick)
                             :echo-poses next-echoes
                             :active-channels chans1
                             :channel-timers timers1
                             :lasers lasers
                             :haste? haste?
                             :last-fp fp)
                      (update :current-tape (fn [t] (if (:alive? p0) (conj t ins) t)))
                      (update :causal-log into @causal)
                      (update :trace conj {:tick (inc tick) :x (:x p1) :z (:z p1)
                                           :moving? moving? :haste? haste?
                                           :won? won1 :alive? alive1
                                           :channels chans1
                                           :echo-blocked? (boolean blocked-by-echo?)
                                           :echo-count (count echo-tapes)}))))
    {:tick (inc tick) :tx tx :fp fp :won? won1 :alive? alive1 :lasers lasers :channels chans1 :haste? haste?}))

(defn- init-echo-poses [level n]
  (let [[sx sz] (:spawn level)]
    (mapv (fn [idx]
            {:id (keyword (str "echo-" (inc idx)))
             :x (+ (double sx) 0.5) :z (+ (double sz) 0.5)
             :vx 0.0 :vz 0.0 :yaw 0.0
             :dash-cd 0 :dashing 0 :wind-boost 0 :portal-cd 0 :stamina 100.0})
          (range n))))

(defn rewind-and-clone!
  "SIGNATURE EIDOLON MECHANIC:
   Rewind `datom.db.multiverse` cleanly back to tick 0 in O(Δ) AND promote the
   previous timeline's recorded input tape into a living Golden Eidolon Clone.
   Automatically trims leading idle dead ticks on Echo #1!"
  [session]
  (let [level (:level session)
        st-a  (:state session)
        st    @st-a
        tape0 (:current-tape st)
        prev  (:echo-tapes st)
        ;; Trim leading dead idle ticks on Echo #1 (no prior dependency!)
        tape  (if (empty? prev) (trim-leading-idle tape0) tape0)
        max-e (:max-echoes level)
        new-tapes (if (and (seq tape) (< (count prev) max-e))
                    (conj prev tape)
                    prev)]
    (mv/rewind-to! (:mv session) 0)
    (swap! st-a assoc
           :tick 0
           :current-tape []
           :echo-tapes new-tapes
           :echo-poses (init-echo-poses level (count new-tapes))
           :active-channels #{}
           :channel-timers {}
           :lasers []
           :haste? false
           :causal-log (conj (:causal-log st)
                             {:tick 0 :kind :timeline-split
                              :echo-count (count new-tapes)
                              :trimmed-ticks (- (count tape0) (count tape))
                              :reason (str "Rewound to tx 0 & spawned Golden Echo #" (count new-tapes)
                                           " (" (count tape) " ticks)")}))
    {:echo-count (count new-tapes) :recorded-ticks (count tape)}))

(defn pop-last-echo!
  "Anti-Dead-Time #4 (`Z` key): Undo ONLY the most recent Golden Echo and rewind
   to tick 0 while keeping all earlier Echoes intact — zero tedious re-recording!"
  [session]
  (let [level (:level session)
        st-a  (:state session)
        st    @st-a
        prev  (:echo-tapes st)
        new-tapes (if (seq prev) (pop prev) [])]
    (mv/rewind-to! (:mv session) 0)
    (swap! st-a assoc
           :tick 0
           :current-tape []
           :echo-tapes new-tapes
           :echo-poses (init-echo-poses level (count new-tapes))
           :active-channels #{}
           :channel-timers {}
           :lasers []
           :haste? false
           :causal-log (conj (:causal-log st)
                             {:tick 0 :kind :echo-unwoven
                              :echo-count (count new-tapes)
                              :reason (str "Unwove last Echo (" (count new-tapes) " remaining)")}))
    {:echo-count (count new-tapes)}))

(defn verify-solution!
  "Authoritatively replay a multi-echo solution `{:echo-tapes [[...] ...] :player-tape [...]}`
   headlessly in Enchant and return full win state, SHA-256 fingerprint, trace & star rating!"
  [level {:keys [echo-tapes player-tape]}]
  (let [t0 (now-us)
        sess (create-session level)]
    (doseq [et echo-tapes]
      (doseq [ins et] (step! sess ins))
      (rewind-and-clone! sess))
    (doseq [ins player-tape] (step! sess ins))
    (let [t1 (now-us)
          p  (mv/get-entity (:mv sess) :player)
          st @(:state sess)
          won? (boolean (:won? p))
          echoes (count (:echo-tapes st))
          ticks (:tick st)
          stars (if-not won?
                  0
                  (+ 1
                     (if (<= echoes (:par-echoes level)) 1 0)
                     (if (<= ticks (:par-ticks level)) 1 0)))]
      {:level-id (:id level)
       :won? won?
       :alive? (boolean (:alive? p))
       :ticks ticks
       :echoes-used echoes
       :stars stars
       :fingerprint (:last-fp st)
       :verify-us (- t1 t0)
       :causal-events (count (:causal-log st))
       :trace (:trace st)
       :causal-log (:causal-log st)})))
