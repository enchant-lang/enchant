(ec.sys/add-load-path "packages/gaming/src")

(ns gaming.gaming-test
  "Comprehensive test suite for Eidolon v0.3 & Echoes of Sunspire (10-Level Campaign):
   - Declarative level DSL + static contract validation (including Sun-Portal pairing)
   - Procedural 3D Diorama Scene IR compilation across all 10 sanctuaries & 6 moods
   - Anti-Dead-Time mechanics: leading-idle trim, `pop-last-echo!`, Timed Switches,
     Wind-Slipstreams, Sun-Portals, and causally consistent Echo Haste Aura
   - Deterministic certification of ALL 10/10 sanctuaries with 3 Solar Mastery Stars each
   - Enchant Thrill Formula & Octalysis 8-Core-Drive balance validation
   - HTTP APIs: `/`, `/api/health`, `/api/campaign`, `/api/thrill`, `/api/verify-replay`, `/api/compile-custom`"
  (:require [clojure.test :refer [deftest is testing]]
            [gaming :as e]
            [gaming.levels.sunspire :as sun]
            [ec.data.json :as json]))

(deftest dsl-and-static-validation-test
  (testing "all 10 Sunspire campaign sanctuaries compile cleanly and pass static contracts"
    (is (= 10 (count e/sunspire-campaign)))
    (doseq [lvl e/sunspire-campaign]
      (let [v (e/validate lvl)]
        (is (:ok? v) (str "Level " (:id lvl) " failed validation: " (:findings v))))))
  (testing "static validator catches orphan gates, vaults without keys, and unpaired portals"
    (let [bad (e/level {:id :bad :name "Bad"
                        :tiles ["#####"
                                "#P.a#"
                                "#O.D*"
                                "#####"]})
          v (e/validate bad)]
      (is (not (:ok? v)))
      (is (some #(= (:code %) :orphan-gate) (:findings v)))
      (is (some #(= (:code %) :vault-without-key) (:findings v)))
      (is (some #(= (:code %) :unpaired-portal) (:findings v))))))

(deftest diorama-scene-compilation-test
  (testing "every sanctuary compiles to rich 3D Diorama Scene IR"
    (doseq [lvl e/sunspire-campaign]
      (let [d (e/compile-diorama lvl)]
        (is (> (count (:tiles d)) 40))
        (is (= (count (:tiles d)) (count (:cliffs d))))
        (is (> (count (:waterfalls d)) 10))
        (is (> (count (:trees d)) 8))
        (is (>= (count (:lights d)) 3))
        (is (= 8 (count (:spires d))))
        (is (= 18 (count (:clouds d))))))))

(deftest anti-dead-time-mechanics-test
  (testing "trim-leading-idle strips leading dead ticks on Echo #1 and pop-last-echo! unwinds cleanly"
    (let [s (e/session sun/level-1)]
      (dotimes [_ 10] (e/step! s #{}))
      (dotimes [_ 12] (e/step! s #{:right}))
      (let [r1 (e/rewind-and-clone! s)]
        (is (= 1 (:echo-count r1)))
        (is (= 12 (:recorded-ticks r1)))) ;; 10 leading idle ticks stripped!
      (dotimes [_ 8] (e/step! s #{:right}))
      (e/rewind-and-clone! s)
      (is (= 2 (count (:echo-tapes @(:state s)))))
      (let [u (e/pop-last-echo! s)]
        (is (= 1 (:echo-count u)))
        (is (= 0 (:tick @(:state s))))))))

(deftest all-ten-levels-solvable-certified-and-thrill-rated-test
  (testing "Level IV Sentinel's Gaze cannot be cheesed without an Echo"
    (let [cheese (e/verify-solution! sun/level-4 {:echo-tapes [] :player-tape (vec (repeat 130 #{:right}))})]
      (is (not (:won? cheese)))
      (is (not (:alive? cheese)))))

  (testing "ALL 10 sanctuaries are 100% solvable, 3-star certified, and rated by Enchant Thrill Formula"
    (let [pairs (mapv (fn [lvl] [lvl (e/choreograph lvl (get e/sunspire-plans (:id lvl)))])
                      e/sunspire-campaign)
          camp  (e/rate-campaign pairs)]
      (is (> (:avg-thrill camp) 65.0))
      (is (< (:avg-dead-time-pct camp) 22.0))
      (doseq [[lvl sol] pairs]
        (let [cert (e/certify! lvl sol)
              tr   (e/rate-level lvl sol)]
          (is (:certified? cert) (str "Cert failed for " (:id lvl)))
          (is (:won? cert) (str "Not won: " (:id lvl)))
          (is (= 3 (:stars cert)) (str "Expected 3 stars on " (:id lvl) " got " (:stars cert)))
          (is (> (:score tr) 45.0))
          (is (>= (get-in tr [:octalysis :white-hat]) (get-in tr [:octalysis :black-hat]))))))))

(deftest argus-causal-and-http-api-test
  (testing "why-blocked? explains sealed gates before Echo activates Switch 1"
    (let [s (e/session sun/level-1)
          why (e/why-blocked? s)]
      (is (= 1 (count why)))
      (is (= :gate (:kind (first why))))))

  (testing "HTTP handler serves v0.3 WebGL2 game, Thrill curve, replay cert & Level Forge"
    (let [h (e/make-handler e/sunspire-campaign)
          r-html  (h {:method "GET" :path "/"})
          r-head  (h {:method "HEAD" :path "/"})
          r-hlth  (h {:method "GET" :path "/api/health"})
          r-thr   (h {:method "GET" :path "/api/thrill"})
          e1 (vec (concat (repeat 16 ["right"]) (repeat 32 ["up"])))
          pl (vec (concat (repeat 24 []) (repeat 110 ["right"])))
          r-ver   (h {:method "POST" :path "/api/verify-replay"
                      :body (json/encode {:level_id "dawn-terrace" :echo_tapes [e1] :player_tape pl})})
          v-body  (json/decode (:body r-ver))
          r-forge (h {:method "POST" :path "/api/compile-custom"
                      :body (json/encode {:name "Test Forge" :mood "celestial-zenith" :max_echoes 2
                                          :tiles [" ~TTTT~ "
                                                  "~T#1#T~"
                                                  "~L.P.a*"
                                                  " ~TTTT~ "]})})
          f-body  (json/decode (:body r-forge))]
      (is (= 200 (:status r-html)))
      (is (clojure.string/includes? (:body r-html) "ECHOES OF SUNSPIRE"))
      (is (clojure.string/includes? (:body r-html) "Octalysis"))
      (is (= 200 (:status r-head)))
      (is (= 200 (:status r-hlth)))
      (is (= 200 (:status r-thr)))
      (is (= 200 (:status r-ver)))
      (is (= true (get v-body "certified?")))
      (is (= 3 (get v-body "stars")))
      (is (= 200 (:status r-forge)))
      (is (= true (get f-body "ok?")))
      (is (number? (get-in f-body ["thrill" "score"]))))))

(let [r (clojure.test/run-tests 'gaming.gaming-test)]
  (assert (and (pos? (:test r 0))
               (zero? (:fail r 0))
               (zero? (:error r 0)))
          (str "Eidolon v0.3 tests failed: " r))
  :ok)
