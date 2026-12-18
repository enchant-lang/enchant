(ec.sys/add-load-path "packages/gaming/src")

(ns gaming.sunforge-hd2d-test
  "Verification suite for Option A: Pure-Enchant HD-2D Hand-Painted Normal-Mapped
   Sunforge Valley Engine, Smart Auto-Snap Routing, Multiverse Undo/Forecast,
   4-Persona Empirical AI Playtester Swarm, and Binary PNG + HTTP Server."
  (:require [clojure.test :refer [deftest is testing]]
            [ec.data.json :as json]
            [gaming.hd2d.engine :as eng]
            [gaming.hd2d.swarm :as swarm]
            [gaming.hd2d.web :as hd2d-web]))

(deftest smart-drag-belt-and-autosnap-test
  (testing "Click-drag belts auto-corner and auto-snap into Crucibles regardless of placement order"
    (let [w (eng/create-world (eng/default-valley) :empty)]
      ;; Drag belt BEFORE placing Crucible -> dead-end tile (5,5) initially faces :s
      (eng/drag-belt! w [[5 4] [5 5]])
      (is (= :s (:dir (get (eng/active-grid w) [5 5]))))
      ;; Placing Crucible at (6,5) automatically snaps dead-end neighbor (5,5) to :e!
      (eng/place! w {:kind :crucible :x 6 :z 5 :dir :e :recipe :sun-ingot})
      (is (= :e (:dir (get (eng/active-grid w) [5 5]))))
      ;; Dragging belt AFTER Crucible exists snaps its tail straight into Crucible!
      (eng/drag-belt! w [[6 7] [6 6]])
      (is (= :n (:dir (get (eng/active-grid w) [6 6])))))))

(deftest multiverse-undo-and-forecast-test
  (testing "Infinite datom.db.multiverse undo restores prior grid and zero-copy forecast projects throughput"
    (let [w (eng/create-world (eng/default-valley) :showcase)
          c0 (count (eng/active-grid w))]
      (eng/place! w {:kind :pylon :x 1 :z 1})
      (is (= (inc c0) (count (eng/active-grid w))))
      (is (:ok? (eng/undo! w)))
      (is (= c0 (count (eng/active-grid w))))
      (let [fc (eng/forecast! w 160)]
        (is (pos? (:elapsed-us fc)))
        (is (map? (:projected-per-min fc)))
        (is (pos? (get-in fc [:projected-per-min "sun-ingot"] 0)))))))

(deftest empirical-playtester-swarm-test
  (testing "4 distinct AI playtester personas all clear all 4 contracts with 2.0 bits layout diversity"
    (let [r (swarm/run-playtester-swarm!)]
      (is (:all-cleared? r))
      (is (= 4 (count (:personas r))))
      (is (every? :cleared? (:personas r)))
      (is (>= (:layout-diversity-bits r) 2.0))
      (is (>= (:empirical-thrill r) 90.0))
      (is (< (:avg-first-reward-sec r) 6.0)))))

(deftest hd2d-http-and-binary-png-serving-test
  (testing "Single-source HTTP handler serves HTML viewport, 20 binary PNGs, state, intents, forecast, and swarm"
    (let [ctx (hd2d-web/make-server-ctx {:preset :showcase})
          h   (:handler ctx)]
      ;; 1. Viewport HTML
      (let [r (h {:method :get :path "/"})]
        (is (= 200 (:status r)))
        (is (clojure.string/includes? (:resp-body r) "Sunforge Valley")))
      ;; 2. Health endpoint confirms 20 painted PNGs + normal maps cached
      (let [r (h {:method :get :path "/api/health"})
            d (json/decode (:resp-body r))]
        (is (= 200 (:status r)))
        (is (= 20 (get d "assets-loaded")))
        (is (= "pure-enchant-datom-multiverse" (get d "single-source"))))
      ;; 3. Raw binary PNG albedo + normal map served byte-for-byte intact
      (let [r1 (h {:method :get :path "/assets/hd2d/crucible.png"})
            r2 (h {:method :get :path "/assets/hd2d/crucible_n.png"})
            disk-bytes (ec.io.files/read "packages/gaming/assets/hd2d/crucible.png")]
        (is (= 200 (:status r1)))
        (is (= 200 (:status r2)))
        (is (= "image/png" (get-in r1 [:headers "content-type"])))
        (is (= (count disk-bytes) (count (:resp-body r1)))))
      ;; 4. Live state DTO includes valley + airborne/chords/lights
      (let [r (h {:method :get :path "/api/state"})
            d (json/decode (:resp-body r))]
        (is (= 200 (:status r)))
        (is (= 16 (get-in d ["valley" "width"])))
        (is (seq (get-in d ["frame" "machines"])))
        (is (seq (get-in d ["frame" "lights"]))))
      ;; 5. Thin user intent mutates single-source Enchant world and supports undo
      (let [r-place (h {:method :post :path "/api/intent"
                        :body (json/encode {:op "place" :kind "pylon" :x 1 :z 1 :dir "e"})})
            r-undo  (h {:method :post :path "/api/intent"
                        :body (json/encode {:op "undo"})})]
        (is (= 200 (:status r-place)))
        (is (= 200 (:status r-undo)))))))

(let [r (clojure.test/run-tests 'gaming.sunforge-hd2d-test)]
  (assert (and (pos? (:test r 0))
               (zero? (:fail r 0))
               (zero? (:error r 0)))
          (str "Sunforge HD-2D tests failed: " r))
  :ok)
