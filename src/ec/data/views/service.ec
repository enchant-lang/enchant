(ns ^:native ec.data.views.service
  (:require [ec.runtime.concurrent.actor :as actor]
            [ec.data.views :as dg]
            [ec.data.history :as img]))

;; ============================================================================
;; ec.data.views.service — Live Reactive DBSP + Bidirectional Putback View Server
;;
;; Runs on a 160-byte stackless M:N fiber (`ec.runtime.concurrent.actor/start-server`), combining:
;;   - Bitemporal `ec.data.history` transaction log (time-travel + zero image rot)
;;   - Algebraically fused `ec.data.views` O(|delta|) incremental materialized view
;;   - Bidirectional `ec.data.history/putback` UI edit validation & commit
;;   - Live `ec.pubsub/broadcast` minimal patch fan-out to WebSocket/actor subscribers
;; ============================================================================

(defn mount-dbsp!
  "Mount a live reactive DBSP + bitemporal image actor broadcasting minimal
   O(|delta|) patch frames on `pubsub-topic`."
  [pubsub-topic plan-stages]
  (let [init {:topic pubsub-topic
              :image (img/new-image)
              :view  (dg/compile-view plan-stages)}]
    (actor/start-server
      init
      {:call (fn [req st]
               (let [op (first req)]
                 (cond
                   (= op :delta)
                   (let [row    (nth req 1)
                         weight (nth req 2)
                         pair   (dg/step-pipeline (:view st) row weight)
                         v2     (first pair)
                         patches (second pair)
                         txr    (img/transact (:image st)
                                              [[(if (> weight 0) :add :retract)
                                                (or (:id row) (:step-count v2))
                                                :row row]])
                         frame  {:op      :live/dbsp-patches
                                 :tx      (:tx-id txr)
                                 :patches patches}]
                     (when (not (empty? patches))
                       (ec.pubsub/broadcast (:topic st) frame))
                     [frame (assoc st :image (:image txr) :view v2)])

                   (= op :putback)
                   (let [projected (nth req 1)
                         new-val   (nth req 2)
                         pb        (img/putback projected new-val)]
                     (if (not (:ok pb))
                       [pb st]
                       (let [txr   (img/transact (:image st) (:tx pb))
                             frame {:op :live/putback-committed :tx (:tx-id txr) :datoms (:tx pb)}]
                         (ec.pubsub/broadcast (:topic st) frame)
                         [frame (assoc st :image (:image txr))])))

                   (= op :snapshot)
                   [{:tx      (- (:next-tx (:image st)) 1)
                     :totals  (:group-totals (:view st))
                     :fusions (:fusions (:view st))
                     :world   (img/as-of (:image st) (:next-tx (:image st)))}
                    st]

                   (= op :as-of)
                   [(img/as-of (:image st) (nth req 1)) st]

                   :else
                   [{:error :unknown-op} st])))})))

(defn push-delta! [live-pid row weight]
  (actor/call live-pid [:delta row weight] 2000))

(defn apply-putback! [live-pid projected new-val]
  (actor/call live-pid [:putback projected new-val] 2000))

(defn snapshot [live-pid]
  (actor/call live-pid [:snapshot] 2000))

(defn as-of [live-pid tx-id]
  (actor/call live-pid [:as-of tx-id] 2000))
