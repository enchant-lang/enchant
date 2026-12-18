;; tests/ec/gaming/v98_native_modernization_test.ec — End-to-end verification
;; of the Enchant v0.98 native modernization of `packages/gaming` & `apps/noctiluca`:
;;   1. Pure-Enchant GPU Shaders (GLSL ES 3.00 + SPIR-V 1.3) & Unified Display List IR
;;      across Native GL, Web, TUI, Headless Framebuffer & WCAG Dark/Light for all 5 games
;;   2. Pure Datom `deftx` Provenance Ledger + K10 Lean Kernel Proofs + M25 `datom.inspect`
;;   3. Incremental O(Δ) DBSP Reachability (`gaming.dbsp`) for Noctiluca, Sunforge & Sunspire
;;   4. Unified Formal Proofs (`gaming.proof`: K10 + `dev.verify.affine` + `logic/run` + Argus + Z3)
;;   5. `scenario` + `scenario.ux` Page, Whole-Journey & Whole-App UX + `logic` Proofs
;;   6. Live HTTP v0.98 endpoints across Sunspire, Leyforge & Sunforge handlers

(ns gaming.v98-native-modernization-test
  (:require [clojure.test :refer [deftest is run-ns-report]]
            [ec.data.json :as json]
            [gaming :as g]
            [gaming.dbsp :as dbsp]
            [gaming.gpu :as gpu]
            [gaming.hd2d.engine :as hd2d]
            [gaming.hd2d.reef :as reef]
            [gaming.hd2d.web :as hd2d-web]
            [gaming.ledger :as ledger]
            [gaming.levels.sunspire :as sunspire]
            [gaming.leyforge.sim :as lsim]
            [gaming.leyforge.web :as lf-web]
            [gaming.proof :as gproof]
            [gaming.ux :as gux]
            [gaming.web :as gweb]
            [noctiluca :as noct]))

(deftest gpu-shaders-and-unified-display-list-across-all-five-games
  (let [suite (gpu/compile-shader-suite)
        albedo-tid (ec.gl/upload-texture! 2 2 (vec (repeat 16 240)))
        normal-tid (ec.gl/upload-texture! 2 2 (vec (repeat 16 128)))
        sf-world (hd2d/create-world)
        ss-sess  (g/session (first sunspire/campaign))
        lf-fact  (lsim/create-factory)
        nc-frame (noct/frame 0 0 [[2 1] [3 2]])
        sf-res   (gpu/compile-and-verify-gpu-frame!
                   (gpu/sunforge-gpu-view sf-world {:sprite-albedo albedo-tid :sprite-normal normal-tid}))
        ss-res   (gpu/compile-and-verify-gpu-frame! (gpu/sunspire-gpu-view ss-sess))
        lf-res   (gpu/compile-and-verify-gpu-frame! (gpu/leyforge-gpu-view lf-fact))
        nc-res   (gpu/compile-and-verify-gpu-frame! (noct/gpu-view 0 0 [[2 1] [3 2]]))
        vs-res   (gpu/compile-and-verify-gpu-frame! (gpu/vesper-gpu-view {:scene-name "The Glen" :tempo 76}))]
    (is (= 6 (:count suite)))
    (is (pos? (get-in suite [:spirv-compositor :word-count])))
    (is (every? #(and (= :glsl-es-300 (:target %)) (string? (:glsl %)))
                (vals (:shaders suite))))
    (doseq [[label r] [[:sunforge sf-res] [:sunspire ss-res] [:leyforge lf-res]
                       [:noctiluca nc-res] [:vesper vs-res]]]
      (is (= true (:ok? r)) (str "GPU verification failed for " label ": " r))
      (is (= true (:has-shader? r)))
      (is (= true (:has-mesh? r)))
      (is (= true (:has-render-target? r)))
      (is (= [320 200] (:headless-dims r)))
      (is (= {:dark true :light true} (:wcag r))))
    (ec.gl/free-texture! albedo-tid)
    (ec.gl/free-texture! normal-tid)))

(deftest datom-deftx-ledger-k10-proofs-and-m25-moldable-inspect
  (let [conn (ledger/open-ledger!)
        tx1  (ledger/record-sunspire-clear! conn {:id "clr-1" :level-id "sun-garden" :ticks 38 :echoes 1 :stars 3 :digest "d1"})
        tx2  (ledger/record-factory-snapshot! conn {:id "fac-1" :game :sunforge :tick 80 :essence 180 :machines 6 :thrill 95})
        tx3  (ledger/record-noctiluca-tide! conn {:id "tide-1" :seed 0 :stage 0 :power 15 :target 12 :lit-count 7 :status "gift"})
        insp (ledger/inspect-ledger-tx conn tx1)
        sum  (ledger/ledger-summary conn)
        w-sf (ledger/inspect-world :sunforge (hd2d/create-world))
        w-ss (ledger/inspect-world :sunspire (g/session (first sunspire/campaign)))
        w-nc (ledger/inspect-world :noctiluca (noct/frame 0 0 [[2 1]]))]
    (is (= true (:all-tx-fns-verified? sum)))
    (is (= 5 (count (:tx-fn-proofs sum))))
    (is (= :verified (get-in insp [:tx-fn-proof :proof-status])))
    (is (= true (get-in insp [:tx-fn-proof :pure?])))
    (is (= #{} (get-in insp [:tx-fn-proof :caps])))
    (is (= #{:gaming.view/certified-clears :gaming.view/proof-receipts}
           (set (:stored-views sum))))
    (is (= 1 (get-in sum [:counts :clears])))
    (is (= 1 (get-in sum [:counts :factories])))
    (is (= 1 (get-in sum [:counts :tides])))
    (is (some? (:bitemporal w-sf)))
    (is (some? (:causal w-ss)))
    (is (= 4 (get-in w-nc [:structural :lit])))))

(deftest incremental-dbsp-exact-parity-across-noctiluca-sunforge-and-sunspire
  ;; 1. Noctiluca multi-step DBSP parity (plant + storm washout)
  (let [actions [[2 1] [3 2] [5 0] [6 3] [-2 0] [-1 1]]
        fr-dbsp (noct/frame-dbsp 0 0 actions)
        fr-ref  (noct/frame 0 0 actions)]
    (is (= true (get-in fr-dbsp [:dbsp :exact-parity?])))
    (is (= (:lit fr-ref) (:lit fr-dbsp)))
    (is (= (:open fr-ref) (:open fr-dbsp)))
    (is (= (:links fr-ref) (:links fr-dbsp))))
  ;; 2. Sunforge Valley logistics DBSP connectivity & O(Δ) break/repair detection
  (let [w (hd2d/create-world)
        d0 (dbsp/logistics-dbsp-init w)
        rep0 (dbsp/logistics-dbsp-report d0)
        _  (hd2d/place! w {:kind :extractor :x 1 :z 1 :dir :e})
        d1 (dbsp/logistics-dbsp-step d0 w)
        rep1 (dbsp/logistics-dbsp-report d1)]
    (is (= [7 5] (:spire rep0)))
    (is (some #{[3 3]} (:connected-extractors rep0)))
    (is (some #{[1 1]} (:orphaned-extractors rep1))))
  ;; 3. Sunspire gate/bridge DBSP walkability closure
  (let [gated-lvl (first (filter #(seq (:gates %)) sunspire/campaign))
        s0 (dbsp/sunspire-dbsp-init gated-lvl #{} false)
        all-ch (set (map :channel (concat (:gates gated-lvl) (:bridges gated-lvl))))
        s1 (dbsp/sunspire-dbsp-step s0 all-ch true)
        r0 (dbsp/sunspire-goal-reachable? s0)
        r1 (dbsp/sunspire-goal-reachable? s1)]
    (is (= true (:goal-reachable? r1)))
    (is (>= (:reachable-tiles r1) (:reachable-tiles r0)))))

(deftest unified-formal-proofs-and-scenario-ux-pages-journeys-and-app
  (let [conn (ledger/open-ledger!)
        nf   (noct/frame 0 0 [[2 1] [3 2]])
        pr   (gproof/prove-all-games! {:conn conn :noctiluca-frame nf})
        app  (gux/evaluate-gaming-suite-app {:noctiluca-frame-fn noct/frame :conn conn})
        sum  (ledger/ledger-summary conn)]
    ;; Formal proofs (K10 + Affine + miniKanren + Argus + Z3 4h Thrill)
    (is (= true (:ok? pr)))
    (is (= :checked (get-in pr [:k10 :status])))
    (is (= 3 (get-in pr [:k10 :checked])))
    (is (= true (get-in pr [:affine :ok?])))
    (is (= 6 (get-in pr [:affine :count])))
    (is (= true (get-in pr [:sunspire :logic :ok?])))
    (is (= true (get-in pr [:leyforge :dag-logic :ok?])))
    (is (= true (get-in pr [:leyforge :thrill-4h-proven?])))
    (is (= true (get-in pr [:noctiluca :ok?])))
    (is (= true (:ok? (noct/verify-frame 0 0 [[2 1] [3 2]]))))
    ;; Page, Whole-Journey & Whole-App UX + `logic` navigation & consistency proofs
    (is (= :ux/app (:kind app)))
    (is (= true (:pass? app)))
    (is (>= (:overall app) 95))
    (is (= "A" (:grade app)))
    (is (= true (get-in app [:app-proof :all-reachable?])))
    (is (= true (get-in app [:app-proof :consistent?])))
    (is (= true (get-in app [:app-proof :proven?])))
    (is (= 6 (get-in app [:summary :page-count])))
    (is (= 4 (get-in app [:summary :journey-count])))
    (is (>= (get-in sum [:counts :proof-receipts]) 5))
    (is (>= (get-in sum [:counts :ux-audits]) 5))))

(deftest v98-http-endpoints-across-sunspire-leyforge-and-sunforge
  (let [h-ss (gweb/make-handler [(first sunspire/campaign)])
        h-lf (lf-web/make-handler)
        h-sf (:handler (hd2d-web/make-server-ctx {:preset :starter}))
        r-ss (h-ss {:method :get :path "/api/v98/status"})
        r-lf (h-lf {:method :get :path "/api/v98/ux"})
        r-sf (h-sf {:method :get :path "/api/v98/logistics"})
        d-ss (json/decode (or (:body r-ss) (:resp-body r-ss)))
        d-lf (json/decode (or (:body r-lf) (:resp-body r-lf)))
        d-sf (json/decode (or (:body r-sf) (:resp-body r-sf)))]
    (is (= 200 (:status r-ss)))
    (is (= 6 (get d-ss "shader-count")))
    (is (= 5 (get d-ss "deftx-verified")))
    (is (= 200 (:status r-lf)))
    (is (= true (get d-lf "pass?")))
    (is (= 200 (:status r-sf)))
    (is (some? (get d-sf "spire")))))

(let [r (run-ns-report "gaming.v98-native-modernization-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (when (seq (:failed r))
    (println "FAILED:" (:failed r) (:failure-details r)))
  (assert (= 0 (count (:failed r))))
  (assert (= 5 (count (:passed r)))))
