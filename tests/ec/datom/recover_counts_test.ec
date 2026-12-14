(ns datom.recover-counts-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.apply :as log] [datom.change.dbsp.movable :as m]
            [datom.change.dbsp.transfer :as x] [datom.replica.attributes :as a]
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

;; Export exactly the approved prefix. The source keeps accepting new
;; inputs and the copy changes workers without widening that approval.
(let [root (str (ec.sys/tmp-dir) "/count-net-" (ec.sys/pid) "-" (ec.sys/unique-id))
      source (open-store (str root "/a")) copy (open-store (str root "/b"))
      a (log/handoff! source "tasks" 0 nil "east")
      b (log/handoff! copy "tasks" 0 nil "west")
      from (counts/resume! source a [1] 1 nil)
      to (counts/resume! copy b [1] 2 nil)
      origin ((:pin to))
      socket (str root "/page.sock")
      [status listener] (ec.io.net/listen-unix socket :line)
      pull (fn [head limit]
             (let [job (Task/async #(x/serve-count-page! source [1] head listener))
                   result (x/pull-count-page! to head socket limit :cpu)]
               (assert (= :sent (Task/await job 15000)))
               result))]
  (try
    (assert (= :ok status))
    (let [pins (mapv (fn [n] ((:commit! from) (batch from n) :cpu)) (range 11))
          head (nth pins 8) last-pin (last pins)
          first-page (counts/export-page! source [1] head 0 8)
          second-page (counts/export-page! source [1] head 8 8)]
      (assert (not= (x/count-page-stream head) (x/count-page-stream last-pin)))
      (assert (= 1 (count (:batches second-page))))
      (assert (= head (:through second-page)))
      (assert (= :wrong-history
                 (refusal #(counts/export-page! source [1] (assoc head :receipt "wrong") 0 1))))
      (assert (= :invalid-page (refusal #(counts/export-page! source [1] head 9 1))))
      (assert (= :invalid-request (refusal #(x/pull-count-page! to head socket 9 :cpu))))
      ;; Fail after computing seven batches. Neither the local pin nor
      ;; the durable cursor can expose a partially accepted page.
      (doseq [bad [(assoc-in first-page [:batches 7 3] [[1 7 -1]])
                   (assoc-in first-page [:batches 7] (nth (:batches first-page) 6))
                   (assoc first-page :through head)
                   second-page]]
        (assert (some? (refusal #((:commit-page! to) bad :cpu))))
        (assert (= origin ((:pin to))))
        (assert (zero? (log/position (d/db copy) "tasks"))))
      (doseq [bad [(assoc first-page :head last-pin)
                   (assoc first-page :after head)
                   (assoc first-page :extra true)
                   (assoc first-page :batches [])]]
        (with-redefs [x/fetch! (fn [& _] bad)]
          (assert (= :invalid-frame (refusal #(x/pull-count-page! to head socket 8 :cpu))))))
      (let [sync store/sync!]
        (with-redefs [store/sync! (fn [s] (sync s) (throw (ex-info "lost" {:kind :lost})))]
          (assert (= :lost (refusal #((:commit-page! to) first-page :cpu))))))
      (assert (= origin ((:pin to))))
      (assert (= 8 (log/position (d/db copy) "tasks")))
      ;; A lost receipt after commit is safe to retry. Check the
      ;; installed receipt, even for a retry at exactly the same offset.
      (let [other (assoc-in first-page [:batches 7 3] [[1 77 1]])
            alternate (assoc-in other [:through :receipt] (a/digest (last (:batches other))))]
        (assert (= :wrong-history (refusal #((:commit-page! to) alternate :cpu))))
        (assert (= origin ((:pin to)))))
      (assert (= (:through first-page) (pull head 8)))
      (assert (= head (pull head 8)))
      (assert (= [81] (get-in ((:view to)) [:totals :totals])))
      (assert (= :invalid-request (refusal #(x/pull-count-page! to head socket 1 :cpu))))
      (assert (= last-pin (pull last-pin 8)))
      (assert (= [121] (get-in ((:view to)) [:totals :totals])))
      (let [new (log/handoff! copy "tasks" 11 b "next")
            latest ((:commit! from) (batch from 12) :cpu)
            page (counts/export-page! source [1] latest 11 1)]
        (assert (= :writer-fenced (refusal #((:commit-page! to) page :cpu))))
        (assert (= last-pin ((:pin (counts/resume! copy new [1] 1 last-pin)))))))
    (finally (ec.io.net/close listener) (d/close! source) (d/close! copy) (ec.io.files/rm-rf root))))
