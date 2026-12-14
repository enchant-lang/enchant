(ns datom.recover-counts-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.apply :as log] [datom.change.dbsp.movable :as m]
            [datom.change.dbsp.counts :as counts]))

(defn refusal [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn open-store [p] (d/connect-with (disk/open p {:layout :paged-ranges}) log/schema))
(defn batch [replica x]
  (m/batch (:join ((:view replica))) [[1 x 1]] [[1 3 1]]))

(let [root (str (ec.sys/tmp-dir) "/counts-" (ec.sys/pid) "-" (ec.sys/unique-id))
      source (open-store (str root "/a")) copy (open-store (str root "/b"))
      a (log/handoff! source "slots" 0 nil "east")
      b (log/handoff! copy "slots" 0 nil "west")
      from (counts/resume! source a [1 2] 1 nil)
      to (counts/resume! copy b [1 2] 2 nil)
      origin ((:pin from))
      first-batch (batch from 7)
      commit (:commit! from)]
  (try
    (let [sync store/sync!]
      (with-redefs [store/sync! (fn [s] (sync s) (throw (ex-info "lost" {:kind :lost})))]
        (assert (= :lost (refusal #(commit first-batch :cpu))))))
    (assert (= origin ((:pin from))))
    (assert (= :operation-conflict (refusal #(commit (batch from 8) :cpu))))
    (let [pin (commit first-batch :cpu)]
      (assert (= pin (commit first-batch :auto)))
      (assert (= 1 (:position pin)))
      (assert (= :replica-behind (refusal #(counts/resume! copy b [1 2] 1 pin))))
      (assert (= :wrong-history (refusal #(counts/resume! source a [2 1] 1 nil))))
      (assert (= :invalid-page (refusal #(counts/page! source "slots" [1 2] origin 9))))
      (assert (= :wrong-history
                 (refusal #(counts/page! source "slots" [1 2] (assoc pin :receipt "other") 1)))))
    (dotimes [i 10] (commit (batch from i) :cpu))
    (doseq [n [8 3]]
      (let [page (counts/page! source "slots" [1 2] ((:pin to)) 8)]
        (assert (= n (count page)))
        (doseq [item page] ((:commit! to) item :cpu))))
    (let [pin ((:pin from)) step m/advance-counts replayed (atom [])
          recovered (with-redefs [m/advance-counts
                                   (fn [view batch target]
                                     (swap! replayed conj (second batch))
                                     (step view batch target))]
                      (counts/resume! copy b [1 2] 3 pin))]
      (assert (= [9 10 11] @replayed))
      (assert (= pin ((:pin recovered))))
      (assert (= [121 0] (get-in ((:view recovered)) [:totals :totals])))
      (assert (empty? (counts/page! source "slots" [1 2] pin 8)))
      ;; Two valid local writers can produce identical totals from
      ;; different input bags. Neither history can resume the other.
      (commit (batch from 77) :cpu)
      ((:commit! to) (batch to 88) :cpu)
      (assert (= (get-in ((:view from)) [:totals :totals]) (get-in ((:view to)) [:totals :totals])))
      (assert (= :wrong-history (refusal #(counts/resume! copy b [1 2] 2 ((:pin from))))))
      (assert (= :wrong-history (refusal #(counts/page! source "slots" [1 2] ((:pin to)) 8))))
      (let [next (log/handoff! copy "slots" 12 b "replacement")
            current (counts/resume! copy next [1 2] 1 pin)]
        (assert (= :writer-fenced (refusal #(counts/resume! copy b [1 2] 1 nil))))
        (assert (= :writer-fenced (refusal #((:commit! to) (batch to 90) :cpu))))
        (assert (= 13 (:position ((:commit! current) (batch current 91) :auto))))))
    (finally (d/close! source) (d/close! copy) (ec.io.files/rm-rf root))))
