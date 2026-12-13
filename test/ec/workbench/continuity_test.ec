(ns test.ec.workbench.continuity-test
  (:require [ec.runtime.service :as service] [ec.data.history :as img] [ec.data.history.owner :as owner]
            [ec.dev.live.realm.revision :as revision]))
(ec.sys/add-load-path "examples")
(require '[continuity.native :as desk])

(let [dir (str "/tmp/continuity-" (ec.sys/unique-id) "-" (ec.lang.time/mono :nanosecond))
      svc (desk/boot! dir)]
  (try
    (let [initial (:state (desk/app-spec svc)) snapshot (service/image svc)
          good (:experiment (desk/event svc (assoc initial :studio-source desk/correct-price) [:studio/run]))
          bad (:experiment (desk/event svc (desk/event svc initial [:studio/source "(defn price [cents] (+ cents 300))"]) [:studio/run]))]
      (assert (= [true 1501 3000 1500] (mapv good [:accepted :receipt-charge :new-charge :invoice-charge])))
      (assert (= [[9 1501 1501] [12 1501 1500] [20 1501 1501]] (:days good)))
      (assert (= [false 1800 3001] (mapv bad [:accepted :candidate :new-charge])))
      (let [flat (desk/event svc initial [:studio/source "(defn price [cents] 1500)"])
            first-run (desk/event svc flat [:studio/run])
            captured (desk/event svc first-run [:studio/capture])
            fixed (desk/event svc (desk/event svc captured [:studio/source desk/correct-price]) [:studio/run])]
        (assert (= [true 1500] (mapv (:experiment first-run) [:accepted :new-charge])))
        (assert (= [false 2 3000] (mapv (:experiment captured) [:accepted :test-count :failure-input])))
        (assert (= [true 2 3000] (mapv (:experiment fixed) [:accepted :test-count :new-charge]))))
      (assert (= (:tx-log snapshot) (:tx-log (service/image svc)))))
    (let [receipt (:receipt (service/inspect-receipt (service/image svc) :desk "disputed"))
          old (:revision (:receipt (service/inspect-receipt (service/image svc) :desk "first")))
          base (:revision receipt)
          candidate (desk/release desk/correct-price true)
          snapshot (service/image svc)
          trial (service/replay snapshot :desk "disputed" candidate)
          peer (:image (img/apply-history (img/new-image) (img/history-frame snapshot 0)))]
      (assert (= {:charge 1501} (:reply (service/replay peer :desk "disputed"))))
      (assert (= {:charge 1500} (:reply trial)))
      (assert (= ["first" "disputed"]
                 (mapv #(get-in % [:receipt :id]) (:events (service/ancestry peer :desk "disputed")))))
      (let [refs [[:desk "noise"] [:desk "first"] [:desk "unrelated"] [:desk "disputed"]]
            smaller (service/shrink-witness peer :desk "disputed" refs {:charge 1500})]
        (assert (= [[:desk "first"] [:desk "disputed"]] (:schedule smaller))))
      (assert (= (:tx-log snapshot) (:tx-log (service/image svc))))
      (assert (= :stale-revision (:error (service/publish! svc :desk :repair old candidate {:protocol 2}))))
      (let [parent (ec.runtime.process/self)
            options {:protocol 2 :schema 2 :rebuild-from-receipts {:entry :recover-order :seed {:gross-cents 0}}}]
        (doseq [worker [1 2 3]]
          (ec.runtime.process/spawn
            (fn []
              (let [rs (mapv (fn [n] (service/request! svc :desk [worker n] 17 :counter)) [1 2 3])]
                (ec.runtime.process/send parent [:orders (mapv :ok rs)])))))
        (let [res (service/publish! svc :desk :repair base candidate options)]
          (assert (:ok res))
          (assert (<= 0 (:migration-ns res) 250000000))
          (assert (= res (service/publish! svc :desk :repair base candidate options))))
        (dotimes [_ 3]
          (assert (= [true true true] (receive [:orders done] done (after 10000 :timeout))))))
      (let [world (img/current-world (service/image svc))
            receipts (keep (fn [[k e]] (when (and (vector? k) (= :receipt (first k))) (:value e))) world)
            billed (reduce + (map (fn [r] (let [v (:reply r)] (if (map? v) (:charge v) v))) receipts))]
        (assert (= 11 (count receipts)))
        (assert (= billed (get-in world [[:service :desk] :value :state :gross-cents]))))
      (assert (= :pinned (:error (service/retire! svc :desk old))))
      (assert (= :closed (service/release! svc :desk :counter)))
      (assert (= 1500 (:result (service/drain! svc :desk :invoice))))
      (assert (= 1500 (service/invoke-retained! svc :desk :retained-price [1500])))
      (assert (= :pinned (:error (service/retire! svc :desk old))))
      (assert (= :closed (service/release! svc :desk :retained-price)))
      (assert (:ok (service/retire! svc :desk old)))
      (assert (= 900 (:reply (service/replay (service/image svc) :desk "first"))))
      (let [initial (:state (desk/app-spec svc))
            draft (desk/event svc initial [:desk/fork])
            edit (desk/event svc draft [:desk/edit desk/correct-price])
            check (desk/event svc edit [:desk/try])
            known (img/latest-tx (service/image svc))
            corrected (desk/event svc check [:desk/correct])
            im (service/image svc)]
        (assert (= {:charge 1500} (get-in check [:trial :reply])))
        (assert (= base (get-in (img/world-at im known 12) [:pricing :rule])))
        (assert (= (:id candidate) (get-in (img/world-at im (img/latest-tx im) 12) [:pricing :rule])))
        (assert (= base (get-in (img/world-at im (img/latest-tx im) 20) [:pricing :rule])))
        (assert (= :div (first (desk/view svc corrected))))))
    (finally (service/close! svc)))
  (let [reopened (service/open! dir)]
    (try
      (assert (= {:charge 1501} (:reply (service/replay (service/image reopened) :desk "disputed"))))
      (assert (= 11 (count (filter (fn [[k _]] (= :receipt (first k)))
                                  (filter (fn [[k _]] (vector? k)) (img/current-world (service/image reopened)))))))
      (finally (service/close! reopened) (ec.io.fs/rm-rf dir)))))

;; A second service uses the same public protocol without any desk definitions.
(let [r (revision/prepare [["valid.ec" "(defn valid [s] (int? s))"]
                           ["step.ec" "(defn step [v] (+ v 2))"]
                           ["handle.ec" "(defn handle [s msg] {:state (step s) :reply (step s)})"]]
                          [[:handle [4 :tick] {:state 6 :reply 6}]])
      svc (service/open!)]
  (try
    (assert (:ok (service/publish! svc :clock :boot nil r {:protocol 1 :initial-state 0})))
    (assert (= 2 (:reply (service/request! svc :clock "tick" :tick))))
    (assert (= 2 (:reply (service/request! svc :clock "tick" :tick))))
    (assert (:matches (service/replay (service/image svc) :clock "tick")))
    (let [bad (service/publish! svc :clock :too-slow (:id r) r {:migration-budget-ms 0 :protocol 2})]
      (assert (= false (:ok bad))))
    (assert (= :runtime-unavailable
               (:error (service/replay (service/image svc) :clock "tick" (assoc r :runtime "missing-build")))))
    (assert (= :refused
               (try (revision/prepare [["bad.ec" "(defn bad [s] (ec.io.fs/read s))"]] [[:bad ["x"] 0]])
                    :ok (catch _ :refused))))
    (finally (service/close! svc))))


;; A stale preview stays stale even after another activation reselects identical code.
(let [svc (desk/boot!)]
  (try
    (let [draft (desk/event svc (:state (desk/app-spec svc)) [:desk/fork])
          selected (:expected draft)
          active (:revision (service/inspect-receipt (service/image svc) :desk "disputed"))]
      (assert (:ok (service/publish! svc :desk :renew selected active {:schema 2 :protocol 2})))
      (assert (= :stale-revision (:error (service/publish! svc :desk :old-preview selected active {:schema 2 :protocol 2})))))
    (finally (service/close! svc))))

;; Checked data edits share the activation transaction with code and state.
(let [svc (service/open!)
      files [["valid.ec" "(defn valid [s] (int? s))"]
             ["migrate.ec" "(defn migrate [s] s)"]
             ["prepare.ec" "(defn prepare [rows] (if (= (:ref (:a rows)) (:ref (:b rows))) {:ok false :why :duplicate} {:ok true :datoms [[:add :a :currency :usd] [:add :b :currency :usd]]}))"]]
      revision (revision/prepare files [[:valid [0] true]])
      spec {:keys [:a :b] :entry :prepare}
      opts {:initial-state 0 :data-migration spec}]
  (try
    (assert (= :rejected (try (service/publish! svc :ledger :install nil revision opts) :passed (catch _ :rejected))))
    (assert (= 0 (img/latest-tx (service/image svc))))
    (owner/change! (:writer svc) 0 (fn [_] [[[:add [:data :ledger :a] :ref "A"]
                                             [:add [:data :ledger :b] :ref "B"]] nil]))
    (let [activation (service/publish! svc :ledger :install nil revision opts)
          im (service/image svc)]
      (assert (:ok activation))
      (assert (nil? (get-in (img/as-of im (:basis activation)) [[:data :ledger :a] :currency])))
      (assert (= :usd (get-in (img/as-of im (:tx activation)) [[:data :ledger :a] :currency])))
      (assert (= activation (service/publish! svc :ledger :install nil revision opts))))
    (finally (service/close! svc))))
