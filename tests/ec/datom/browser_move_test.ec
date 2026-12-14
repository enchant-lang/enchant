(ns datom.browser-move-test
  (:require [datom.change.dbsp.movable :as m] [datom.change.dbsp.join :as join]
            [datom.change.dbsp.totals :as t] [dev.verify.model :as model]))

(defn fresh [] {:join (m/start "private" 1) :totals (t/start [0 1])})
(defn refusal [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn push [view left right]
  (m/advance-view view (m/batch (:join view) left right) :cpu))

;; Compare the browser fold with the independent signed product expansion.
;; Zero on either side includes keys that disappear and later reappear.
(defn law [[l r nl nr]]
  (let [active (push (fresh) [[0 1 l]] [[0 2 r]])
        left [[0 1 (- nl l)]] right [[0 2 (- nr r)]]
        b (m/batch (:join active) left right)
        slot (atom active)
        expected (push active left right)
        result (m/install-browser! slot active b (join/move-counts (m/browser-request active b)) 2)]
    (and (= (m/cells (:join expected)) (m/cells (:join result)))
         (= (get-in expected [:join :receipt]) (get-in result [:join :receipt]))
         (= [(* nl nr) 0] (get-in expected [:totals :totals]) (get-in result [:totals :totals])))))

(let [cases (vec (for [l [0 2] r [0 3] nl [0 1 2] nr [0 1 2]] [l r nl nr]))
      proof (model/forall (model/gen-elements cases) law {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 36 (:tried proof))))

(let [active (push (fresh) [[0 5 1] [1 4 2]] [[0 6 1]])
      slot (atom active)
      b (m/batch (:join active) [] [[0 6 -1] [0 7 1] [1 8 2]])
      frame (m/browser-request active b)
      reply (join/move-counts frame)
      install (fn [answer] (m/install-browser! slot active b answer 3))]
  (assert (= [[0 [[5 1]] [[7 1]] 1] [1 [[4 2]] [[8 2]] 4]] (second reply)))
  (doseq [bad [(assoc reply 0 "wrong")
               (assoc-in reply [1 0 2 0 0] 6)
               (assoc-in reply [1 0 3] 0)
               (assoc-in reply [1 1 0] 0)
               (assoc-in reply [1 0 1] [[5 1] [5 1]])
               (assoc reply 1 [(first (second reply))])]]
    (assert (refusal #(install bad)))
    (assert (= active @slot)))
  ;; Same input position, different publisher generation.
  (let [other (update-in active [:join :generation] inc)]
    (assert (= :bad-checkpoint
               (refusal #(m/install-browser! (atom other) other b reply 1)))))
  ;; A different batch won the host slot while the request was in flight.
  (let [winner (push active [] [[0 6 -1]])]
    (reset! slot winner)
    (assert (= :stale-publisher (refusal #(install reply))))
    (assert (= winner @slot)))
  ;; Even a malformed host snapshot cannot export a string as a value code.
  (let [bad (assoc-in active [:join :shards 0 0 0] {"private" 1})]
    (assert (= :bad-row (refusal #(m/browser-request bad b)))))
  (assert (= :gap (refusal #(m/browser-request active (assoc b 1 99)))))
  (assert (= :unknown-group
             (refusal #(m/browser-request active (m/batch (:join active) [[2 3 1]] [])))))
  (assert (= :browser-limit
             (refusal #(m/browser-request (assoc active :totals (t/start (vec (range 257)))) b))))
  (let [invalid (m/batch (:join active) [[0 5 -2]] [])]
    (assert (= :support
               (refusal #(m/install-browser! (atom active) active invalid
                           (join/move-counts (m/browser-request active invalid)) 1))))))
