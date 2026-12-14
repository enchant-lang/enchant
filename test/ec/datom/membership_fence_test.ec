(ns datom.membership-fence-test
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.routing :as r]
            [ec.dev.check.verify.model :as model]))

(def p (a/causal-plan "desk" {:hours :counter}))
(def edits [["job" :hours :add 1]])
(defn open [path] (d/connect-with (disk/open path {:layout :paged-ranges}) r/schema))
(defn clear! [path]
  (doseq [suffix ["" ".blobs"]] (ec.io.fs/rm-rf (str path suffix))))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))

;; One sample of epoch 2, then a directory rollback. Check every
;; pre-dispatch position, including after two replies would suffice.
(defn check! [[op position withdrawn?]]
  (let [path (store/fresh-path ".directory")
        log (atom []) calls (atom 0)
        node (fn [id]
               {:id id :domain id
                :write (fn [edit] (swap! log conj id) (:id edit))
                :read (fn [_] (swap! log conj id) nil)})
        nodes (mapv node ["a" "b" "c"])
        members (fn [] (if (= position (swap! calls inc))
                         {:epoch 2 :nodes (if withdrawn? [] nodes)}
                         {:epoch 1 :nodes nodes}))
        client (fn [out] (r/client out p "writer" members 2))
        run (fn [c] (case op
                      :write (r/deliver! c)
                      :read (r/read! c [])
                      :view (r/read-view! c [] (fn [_] nil))))]
    (try
      (let [out (open path) c (client out)]
        (try
          (when (= op :write) (r/stage-next! c (d/db out) "1" edits))
          (assert (= :membership-regression (refused #(run c))))
          (assert (= (vec (take (- position 2) ["a" "b" "c"])) @log))
          (finally (d/close! out))))
      (let [out (open path) c (client out) before @log]
        (try
          (assert (= 2 (first (:membership (r/status c)))))
          (when withdrawn?
            (assert (= [2 []] (:membership (r/status c))))
            (let [stale (assoc c :members (fn [] {:epoch 2 :nodes nodes}))]
              (assert (= :membership-regression (refused #(run stale))))))
          (assert (empty? (:floor (r/status c))))
          (assert (= :membership-regression (refused #(run c))))
          (assert (= before @log))
          (when (= op :write)
            (assert (= 1 (count (:pending (r/status c)))))
            (let [fresh (assoc c :members (fn [] {:epoch (if withdrawn? 3 2)
                                                   :nodes (vec (reverse nodes))}))]
              (assert (= :confirmed (:status (r/deliver! fresh))))
              (assert (= :idle (:status (r/deliver! fresh))))))
          true
          (finally (d/close! out))))
      (finally (clear! path)))))

(let [cases (vec (for [op [:write :read :view] i [2 3 4] withdrawn? [false true]] [op i withdrawn?]))
      proof (model/forall (model/gen-elements cases) check! {})]
  (assert (= :proven-bounded (:modality proof)))
  (assert (= 18 (:tried proof))))

;; A second client handle can advance the same durable session while
;; the first caller's directory still returns a perfectly stable old pin.
(let [path (store/fresh-path ".overlap") out (open path)
      touched (atom false)
      next (r/local out p "next" "east")
      newer (r/client out p "reader" (fn [] {:epoch 2 :nodes [next]}) 1)
      first-node (assoc next :read (fn [_] (r/read! newer []) nil))
      stale {:id "retired" :domain "west" :read (fn [_] (reset! touched true) nil)
             :write (fn [_] nil)}
      older (r/client out p "reader" (fn [] {:epoch 1 :nodes [first-node stale]}) 1)]
  (try
    (assert (= :membership-regression (refused #(r/read! older []))))
    (assert (= 2 (first (:membership (r/status newer)))))
    (assert (false? @touched))
    (finally (d/close! out) (clear! path))))

;; All replies arrive before an epoch change. Even the diagnostic set of
;; domains must not carry over. Retry with the same edit under the new pin.
(let [path (store/fresh-path ".final") out (open path)
      calls (atom 0)
      node (fn [id] {:id id :domain id :read (fn [_] nil) :write (fn [e] (:id e))})
      nodes (mapv node ["east" "west"])
      members (fn [] {:epoch (if (< (swap! calls inc) 4) 1 2) :nodes nodes})
      c (r/client out p "writer" members 2)]
  (try
    (let [id (r/stage-next! c (d/db out) "1" edits)]
      (assert (= {:status :pending :id id :domains #{}} (r/deliver! c)))
      (assert (empty? (:floor (r/status c))))
      (assert (= {:status :confirmed :id id :domains #{"east" "west"} :epoch 2}
                 (r/deliver! c))))
    (finally (d/close! out) (clear! path))))

;; Misconfigured local aliases must fail before either callback sees
;; the request, even if the operator gave them distinct domain labels.
(let [path (store/fresh-path ".alias") out (open path)
      nodes [(r/local out p "a" "east") (r/local out p "b" "west")]
      c (r/client out p "writer" (fn [] {:epoch 1 :nodes nodes}) 2)]
  (try
    (r/stage-next! c (d/db out) "1" edits)
    (assert (= :duplicate-store (refused #(r/deliver! c))))
    (assert (= :duplicate-store (refused #(r/read! c []))))
    (assert (zero? (:high (a/head (d/db out) p))))
    (assert (empty? (:floor (r/status c))))
    (assert (= 1 (count (:pending (r/status c)))))
    (finally (d/close! out) (clear! path))))

;; A valid empty directory can arrive after the last remote call. Neither
;; its data nor its acknowledgements may escape under a withdrawn pin.
(let [path (store/fresh-path ".withdraw") out (open path)
      dir (atom nil) retire (fn [] (reset! dir {:epoch 2 :nodes []}))
      node (r/local out p "west" "zone")
      c (r/client out p "writer" #(deref dir) 1)
      old (assoc node :write (fn [edit] (let [id ((:write node) edit)] (retire) id)))]
  (try
    (reset! dir {:epoch 1 :nodes [old]})
    (let [id (r/stage-next! c (d/db out) "one" edits)]
      (assert (= {:status :pending :id id :domains #{}} (r/deliver! c)))
      (assert (= [2 []] (:membership (r/status c))))
      (assert (= :pending (:status (r/deliver! c))))
      (assert (empty? (:floor (r/status c))))
      (assert (= :unavailable (refused #(r/read! c []))))
      (assert (= :unavailable (refused #(r/read-view! c [] (fn [_] nil)))))
      (reset! dir {:epoch 3 :nodes [node]})
      (assert (= {:status :confirmed :id id :domains #{"zone"} :epoch 3} (r/deliver! c)))
      (assert (= 1 (:high (a/head (d/db out) p))))
      (let [before (r/track-reads! c)
            late (assoc node :read (fn [floor]
                                     (let [db ((:read node) floor)]
                                       (reset! dir {:epoch 4 :nodes []})
                                       db)))]
        (reset! dir {:epoch 3 :nodes [late]})
        (assert (= :unavailable (refused #(r/read! c []))))
        (assert (= before (:observation (r/status c))))
        (assert (= [4 []] (:membership (r/status c))))
        (reset! dir {:epoch 5})
        (assert (= :bad-membership (refused #(r/read! c []))))
        (assert (= [4 []] (:membership (r/status c))))
        (reset! dir {:epoch 5 :nodes [node]})
        (assert (= "west" (:node (r/read! c []))))))
    (finally (d/close! out) (clear! path))))
