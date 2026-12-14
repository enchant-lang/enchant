(ns ec.api.approved-stream-test
  (:require [examples.datom-live.desk :as desk]
            [integrations.sync.ownership :as gate] [integrations.preview :as access]
            [gateway.client :as api] [datom :as d] [datom.store :as store]
            [datom.store.durable :as disk] [datom.replica.ballot :as vote]
            [datom.replica.repair :as repair]))

(def root (store/fresh-path ".shared"))
(def p desk/assignments)
(defn disk! [s] (disk/open (str root s) {:layout :paged-ranges}))
(defn ledger [] (access/open-ledger (disk! "ledger")))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))

(let [names ["east" "west" "witness"]
      voters (mapv #(d/connect-with (disk! %) vote/schema) names)
      group (vote/gateway-group "desk" names)
      peers (mapv vote/local voters names)
      dir (fn [is] (gate/approved-directory (vote/directory group (mapv #(nth peers %) is))))
      left (dir [0 2]) right (dir [1 2]) alone (dir [0])
      tasks (d/connect-with (disk! "tasks") repair/schema)
      l (ledger)
      resolve (fn [directory stream] (gate/resolver directory stream p "scope" "east" tasks))
      enroll (fn [directory stream c]
               (gate/approve-stream! directory stream p "scope" c (desk/bind-host c) (desk/reads)))
      assign (fn [stream] (gate/assign-through! left stream p "scope" nil "east" tasks 1))]
  (try
    (doseq [i (range 3)] (vote/enroll! (nth voters i) group (nth names i)))
    (with-redefs [api/read-scope (fn [service & _] {:scope (str "mock-" service)})
                  api/call desk/reply]
      (let [host (desk/bind-host l)
            initial (assign "feed")
            plan (access/prepare host desk/calendar)
            expected #(get (access/view (d/db %) plan) :expected)
            revoke (fn [c directory] (gate/revoke! c plan (expected c) (fn [_ _] [directory p])))]
        (assert (nil? ((resolve right "feed"))))
        (assert (= :not-approved (refused #(enroll left "feed" l))))
        (desk/approve! l host)
        (let [s (enroll left "feed" l)]
          (assert (and (= 2 (:revision s)) (= 64 (count (:approval s)))))
          (assert (= s (enroll right "feed" l)))
          (assert (nil? ((resolve (dissoc left :require-approval) "feed"))))
          (assert (= :no-quorum (refused (resolve alone "feed"))))
          (assert (= :allowed (:status (access/apply! l plan (expected l) :app :run))))
          (assert (= {:error :withdrawal-required} (desk/decide! l host desk/calendar :revoke)))
          (assert (= :no-quorum (refused #(revoke l alone))))
          (assert (= :allowed (:status (access/current (d/db l) plan))))
          (d/close! l)
          ;; Each two-voter subset can authorize with the originating
          ;; ledger closed. The next edit advances the protected cut.
          (doseq [pair [[0 1] [1 2] [0 2]]]
            (assert (string? ((resolve (dir pair) "feed")))))
          (desk/assign! tasks "visit" "visit" "Ada")
          (assert (string? ((resolve right "feed"))))
          (assert (= (:approval s) (:approval (gate/current! left "feed" p "scope")))))
        (let [c (ledger)]
          (try
            ;; Enroll another stream during revocation, outside the writer
            ;; turn. A stale dependency list cannot clear a new binding.
            (assign "other")
            (assert (= {:error :withdrawal-required}
                       (gate/revoke! c plan (expected c)
                         (fn [_ _] (enroll left "other" c) [right p]))))
            (assert (nil? ((resolve left "feed"))))
            (assert (string? ((resolve left "other"))))
            ;; West accepts the closing vote but its reply disappears.
            ;; The local API must still refuse a successful revocation.
            (let [call (get-in right [:peers 0 :call])
                  dropped (atom 0)
                  broken (assoc-in right [:peers 0 :call]
                           (fn [request]
                             (let [reply (call request)]
                               (if (and (= :accept (:op request)) (nil? (get-in request [:value :owner])))
                                 (do (swap! dropped inc) nil) reply))))]
              (assert (= :no-quorum (refused #(revoke c broken))))
              (assert (= 1 @dropped))
              (assert (= :allowed (:status (access/current (d/db c) plan))))
              (assert (nil? ((resolve left "other")))))
            (assert (= :revoked (:status (revoke c right))))
            (doseq [pair [[0 1] [1 2] [0 2]] stream ["feed" "other"]]
              (assert (nil? ((resolve (dir pair) stream)))))
            (let [again (desk/bind-host c)]
              (assert (= :revoked (:status (desk/decide! c again (assoc desk/calendar :resource "pm") :revoke))))
              (desk/decide! c again desk/calendar :review)
              (desk/decide! c again desk/calendar :allow)
              (assert (= :unassigned (refused #(enroll left "feed" c))))
              (assert (= :revoked (:status (desk/decide! c again desk/calendar :revoke)))))
            (finally (d/close! c))))
        (assert (zero? @desk/calls))))
    (finally
      (doseq [c (into voters [tasks l])] (d/close! c))
      (doseq [name (conj names "tasks" "ledger") suffix ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name suffix))))))
