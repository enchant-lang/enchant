(ns ec.api.strict-delivery-test
  (:require [examples.datom-live.desk :as desk]
            [gateway.client :as api] [integrations.preview :as access]
            [integrations.sync.ownership :as gate] [integrations.sync.planner :as rel]
            [integrations.sync.disclosure :as public] [dev.verify.model :as model]
            [datom :as d] [datom.store :as store] [datom.store.durable :as disk]))

(def root (store/fresh-path ".strict"))
(def p desk/assignments)
(def dir {:ballot/group "east"})
(defn refused? [f] (try (f) false (catch _ true)))

;; Change ownership inside the ledger request, after the first authority
;; check. Exercise the real ticket path, including the final recheck.
(defn release-law! [open source old-reply]
  (let [cases (vec (for [reply [:fresh :lost :replay :denied]
                         final ["west" "successor" nil]] [reply final]))
        law (fn [[reply final]]
              (let [owner (atom "west")
                    ask (fn [req]
                          (reset! owner final)
                          (case reply
                            :fresh (source req)
                            :lost nil
                            :replay old-reply
                            :denied "denied\n"))
                    box (open (gate/require-grants dir "feed" p "dispatch" #(deref owner) ask 1000))
                    ticket ((:stage! box) 4 {})
                    frame ((:deliver! box) ticket)]
                (and (= final @owner)
                     (if (and (= :fresh reply) (= "west" final))
                       (= (set desk/people) (:rows frame))
                       (and (= #{} (:rows frame)) (= 0 (:until frame)))))))
        proof (model/forall (model/gen-elements cases) law {})]
    (assert (= :proven-bounded (:modality proof)))
    (assert (= 12 (:tried proof)))))

(let [east (access/open-ledger (disk/open root {:layout :paged-ranges}))
      west (access/open-ledger)]
  (try
    (with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)})
                  api/call desk/reply]
      (let [host (desk/bind-host west) original (desk/bind-host east)
            source (gate/grant-source dir "feed" p "dispatch" east)
            route (atom source) attempts (atom 0) previous (atom nil)
            ask (fn [req] (swap! attempts inc) (@route req))
            resolve (fn [] "west.tenure")
            guard (gate/require-grants dir "feed" p "dispatch" resolve ask 1000)
            graph (rel/graph host desk/people desk/stages)
            open #(public/queued-selection west host graph % (fn [_] true) 60000)]
        (desk/approve! east original)
        (desk/approve! west host)
        (access/pin-reads! east ["east" "feed"] [(:version p) "dispatch"] original (desk/reads))
        (assert (refused? #(open (dissoc guard :release?))))
        (assert (refused? #((:release? (gate/require-grants dir "other" p "dispatch" resolve source 1000)))))
        (let [box (open guard) queue #((:stage! box) 4 {}) send! (:deliver! box)
              first-ticket (queue)
              deliver #(send! (queue))]
          (assert (zero? @attempts))
          (reset! route (fn [req] (reset! previous (source req))))
          (assert (= (set desk/people) (:rows (send! first-ticket))))
          (assert (nil? (send! first-ticket)))
          (assert (= 1 @attempts))
          (release-law! open source @previous)
          ;; A reply from the preceding ticket cannot authorize another.
          (reset! route (fn [_] @previous))
          (assert (= (set desk/people) (:removed (deliver))))
          (reset! route (fn [_] (throw (ex-info "unreachable" {}))))
          (assert (= 0 (:until (deliver))))
          (reset! route source)
          (assert (= (set desk/people) (:added (deliver))))
          (let [slow (fn [req] (let [response (source req)] (ec.system.process/sleep 20) response))
                delayed (open (gate/require-grants dir "feed" p "dispatch" resolve slow 5))]
            (assert (= 0 (:until ((:deliver! delayed) ((:stage! delayed) 4 {}))))))
          (let [pending (queue)]
            (doseq [action [:revoke :allow]] (desk/decide! east original desk/calendar action))
            (assert (= (set desk/people) (:removed (send! pending))))
            (assert (= 0 (:until (deliver)))))
          (assert (= 4 @desk/calls)))))
    (finally
      (d/close! east) (d/close! west)
      (doseq [suffix ["" ".blobs"]] (ec.io.files/rm-rf (str root suffix))))))
