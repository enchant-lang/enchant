(ns ec.api.strict-delivery-test
  (:require [examples.datom-live.desk :as desk]
            [gateway.client :as api] [integrations.preview :as access]
            [integrations.sync.ownership :as gate] [integrations.sync.planner :as rel]
            [integrations.sync.disclosure :as public]
            [datom :as d] [datom.store :as store] [datom.store.durable :as disk]))

(def root (store/fresh-path ".strict"))
(def p desk/assignments)
(def dir {:ballot/group "east"})
(defn refused? [f] (try (f) false (catch _ true)))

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
