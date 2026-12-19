(ns remarkable.store-bujo-test
  (:require [clojure.test :refer [deftest is testing]]
            [datom :as d]
            [remarkable.bujo :as bujo]
            [remarkable.ink :as ink]
            [remarkable.store :as store]))

(deftest rapid-log-shorthand-parser-test
  (testing "Natural Bullet Journal N.A.M.E. + priority + @horizon + #Collection shorthand"
    (let [a (bujo/parse-rapid-line "* Ship xochitl waveform scheduler @today #Paper")]
      (is (= :action (:kind a)))
      (is (= :open (:state a)))
      (is (= :top3 (:priority a)))
      (is (= :today (:horizon a)))
      (is (= "Paper" (:collection a)))
      (is (= "Ship xochitl waveform scheduler" (:text a))))
    (let [n (bujo/parse-rapid-line "- GL16 avoids the black flash on rM2")]
      (is (= :note (:kind n)))
      (is (= :logged (:state n)))
      (is (= "GL16 avoids the black flash on rM2" (:text n))))
    (let [e (bujo/parse-rapid-line "o Measured 12ms pen latency @week")]
      (is (= :event (:kind e)))
      (is (= :weekly (:horizon e))))
    (let [m (bujo/parse-rapid-line "h Calm and focused")]
      (is (= :mood (:kind m)))
      (is (= "Calm and focused" (:text m))))))

(deftest durable-datom-persistence-and-fast-reopen-test
  (let [tmp (str "/tmp/ec-rm-durable-test-" (ec.core.time/unix-now :millisecond))]
    (ec.io.files/mkdir-p tmp)
    (try
      ;; Session 1: write BuJo bullet + Datom ink stroke to durable store
      (let [st1 (store/open! tmp)
            ink1 (ink/open-ink st1)
            added (bujo/rapid-add! st1 "* Persistent BuJo task #Test")
            _ (ink/commit-stroke! ink1 {:doc "bujo:today" :page 0 :anchor "bujo:rapid-log"
                                        :pen :fountain :color 0xFF1A1918 :width 3.2
                                        :points [[100 100 0.8] [140 120 0.9] [180 125 0.7]]})]
        (is (some? (:bujo/id added)))
        (is (= 1 (count (ink/strokes-for ink1 "bujo:today" 0))))
        (store/close! st1))
      ;; Session 2: reopen from durable store — zero ink.edn replay, instant recovery!
      (let [t0 (ec.core.time/monotonic)
            st2 (store/open! tmp)
            dt (- (ec.core.time/monotonic) t0)
            ink2 (ink/open-ink st2)
            bullets (bujo/all-bullets st2)
            strokes (ink/strokes-for ink2 "bujo:today" 0)]
        (is (some #(= (:bujo/text %) "Persistent BuJo task") bullets))
        (is (= 1 (count strokes)))
        (is (< dt 2000) (str "Durable Datom boot took too long: " dt "ms"))
        (store/close! st2))
      (finally
        (ec.io.files/rm-rf tmp)))))

(deftest bujo-lifecycle-tame-and-epistemic-dbsp-test
  (let [st (store/open! :memory)]
    ;; Seed has stale open tasks (B2 age 3d, B3 age 2d, B8 age 4d) -> T.A.M.E. live in O(Δ) DBSP!
    (let [vm0 (bujo/view-model st :today)]
      (is (>= (:tame-count vm0) 2))
      (is (pos? (count (get-in vm0 [:deductions :bridges]))))
      (is (pos? (count (get-in vm0 [:deductions :paradoxes]))))
      (is (pos? (count (get-in vm0 [:deductions :story-echoes])))))
    ;; 1-tap state cycle: open -> done -> migrated -> scheduled -> irrelevant -> open
    (let [b1 (bujo/cycle-state! st "B1")]
      (is (= :done (:bujo/state b1)))
      (is (= "×" (bujo/signifier b1))))
    (let [b1m (bujo/cycle-state! st "B1")]
      (is (= :migrated (:bujo/state b1m)))
      (is (= ">" (bujo/signifier b1m))))
    ;; T.A.M.E. resolve removes item from live O(Δ) DBSP tame-pressure immediately!
    (let [before-n (:tame-count (bujo/view-model st :today))]
      (bujo/tame-act! st "B2" :done)
      (let [after-n (:tame-count (bujo/view-model st :today))]
        (is (= (dec before-n) after-n))))))

(deftest datom-world-speculative-drop-zone-test
  (let [st (store/open! :memory)
        basis0 (d/basis-t (store/db st))
        prop (bujo/prepare-drop st :interbeing "A threshold where memory and silence meet" {:use-ai? false})
        spec (:speculation prop)]
    ;; Speculation MUST NOT mutate $shared DB!
    (is (= basis0 (d/basis-t (store/db st))))
    (is (true? (:safe? spec)))
    (is (pos? (:total-added spec)))
    (is (pos? (:views-affected spec)))
    ;; Committing advances $shared and updates live DBSP views
    (let [res (bujo/commit-drop! st prop)]
      (is (= :interbeing (:zone res)))
      (is (> (d/basis-t (store/db st)) basis0)))))

(deftest durable-ink-eraser-and-as-of-time-travel-test
  (let [st (store/open! :memory)
        ink-h (ink/open-ink st)
        s1 (ink/commit-stroke! ink-h {:doc "scratch" :page 0 :anchor "scratch:sheet"
                                      :pen :fineliner :color 0xFF000000 :width 2.2
                                      :points [[50 50 0.8] [100 50 0.8]]})
        tx1 (last @(:tx-log ink-h))
        _ (ink/commit-stroke! ink-h {:doc "scratch" :page 0 :anchor "scratch:sheet"
                                     :pen :fineliner :color 0xFF000000 :width 2.2
                                     :points [[300 300 0.8] [360 300 0.8]]})]
    (is (= 2 (count (ink/strokes-for ink-h "scratch" 0))))
    ;; Marker Plus eraser removes only the stroke near (75, 50)
    (let [erased (ink/erase-near! ink-h "scratch" 0 75 50 28)]
      (is (= 1 (count erased)))
      (is (= (:uid s1) (:uid (first erased))))
      (is (= 1 (count (ink/strokes-for ink-h "scratch" 0)))))
    ;; Time-travel as-of tx1 still sees the original stroke!
    (is (= 1 (count (ink/strokes-as-of ink-h tx1 "scratch" 0))))
    ;; Redo restores the erased stroke
    (is (some? (ink/redo! ink-h "scratch" 0)))
    (is (= 2 (count (ink/strokes-for ink-h "scratch" 0))))))
