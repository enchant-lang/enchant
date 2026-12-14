(ns datom.publication-window-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [dev.verify.model :as model] [datom.change.dbsp.generation :as route]
            [datom.change.dbsp.publication :as pub] [datom.replica.ballot :as ballot]))

(def root (store/fresh-path ".hosts"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))


(def names ["a" "b" "c"])
(def group (ballot/window-group "totals" names 2))
(defn attempt [f] (try (f) (catch e (:kind (ex-data e)))))
(defn with-voters! [f]
  (let [stores (mapv #(open % ballot/schema) names)]
    (try (f stores (mapv ballot/local stores names))
         (finally (doseq [c stores] (d/close! c))))))
(defn via [peers pair] (ballot/directory group (mapv #(nth peers %) pair)))
(defn keys-at [v] (:keys (disk/stats (:store v))))

;; A passive poll may see a partially accepted vote. It must neither
;; complete it nor return counts without a matching pair of heads.
(defn sample-dir [votes]
  (ballot/directory group
    (mapv (fn [name vote]
            {:name name
             :call (fn [request]
                     (when (and vote (= :head (:op request)))
                       {:request (a/digest request) :revision (first vote)
                        :state {:accepted (second vote) :value {:revision (first vote)}}}))})
          names votes)))
(defn observe-law [votes]
  (let [observed (attempt #(ballot/observed! (sample-dir votes) "counts"))
        chosen (some (fn [v] (when (and v (>= (count (filter #(= v %) votes)) 2)) v)) votes)]
    (= observed (cond chosen {:revision (first chosen)}
                      (< (count (filter some? votes)) 2) :no-quorum
                      :else :unconfirmed))))
(let [v (model/gen-elements [nil [1 1] [1 2] [2 1]])
      proof (model/forall (model/gen-tuple [v v v]) observe-law {})]
  (assert (= [:proven-bounded 64] [(:modality proof) (:tried proof)])))

(let [src (open "src" a/schema) view (open "view" g/schema) out (open "out" sub/schema)
      copy (open "copy" sub/schema) blue (log/handoff! out "counts" 0 nil "blue")
      green (log/handoff! copy "counts" 0 nil "green")
      edit! (fn [i]
              (let [ops (cond-> [["Ada" :status :put (if (even? i) "free" "busy")]]
                          (= i 1) (conj ["v" :owner :put "Ada"]))]
                (a/accept! src policy (a/prepare (d/db src) policy (str "e" i) ops))
                (g/advance! src view query 8 16384 nil)))]
  (try
    (let [initial
          (with-voters!
            (fn [stores peers]
              (doseq [i (range 3)] (ballot/enroll! (nth stores i) group (nth names i)))
              (let [dir (via peers [0 1]) baseline (mapv keys-at stores)
                    poll (pub/state-reader dir feed)]
                (assert (= :unconfirmed (attempt #(poll dir))))
                (assert (= :invalid-membership (attempt #(route/status! dir feed))))
                (assert (= :unconfirmed (attempt #(pub/seed! dir feed copy green 4))))
                (edit! 1)
                (pub/publish! dir feed out blue src view [] nil)
                (let [first-row (ballot/latest! dir "counts" nil)]
                  (assert (= :unconfirmed (attempt #(poll (via peers [2 0])))))
                  (assert (= 1 (get-in (poll (via peers [2 0 1])) [:cursor :position])))
                  (assert (= :no-quorum (attempt #(poll (via peers [0])))))
                  (assert (= {"busy" 1 "free" 0} (:counts (poll dir))))
                  ;; Leave c with a stale first vote, then wrap a and b twice.
                  (assert (= first-row (ballot/latest! (via peers [2 0]) "counts" nil)))
                  (doseq [i (range 2 8)]
                    (edit! i)
                    (pub/publish! dir feed out blue src view [] nil))
                  (assert (= 7 (get-in (poll dir) [:cursor :position])))
                  (let [old (fn [peer]
                              (assoc peer :call (fn [req]
                                                  {:request (a/digest req) :revision 1
                                                   :state {:accepted 1 :value first-row}})))]
                    (assert (= :directory-regressed (attempt #(poll (via (mapv old peers) [0 1]))))))
                  (assert (= [4 4 2] (mapv - (mapv keys-at stores) baseline)))
                  (doseq [v stores]
                    (disk/checkpoint! (:store v))
                    (disk/compact-ranges! (:store v)))
                  first-row))))]
      (with-voters!
        (fn [stores peers]
          (let [dir (via peers [2 1])
                late {:group (:id group) :voter "b" :stream "counts" :revision 1 :number 999}
                send (:call (second peers))]
            (assert (= :wrong-voter
                       (attempt #(ballot/enroll! (first stores) (ballot/window-group "totals" names 3) "a"))))
            (assert (:expired (send (assoc late :op :prepare))))
            (assert (:expired (send (assoc late :op :accept :value initial))))
            (assert (= :resnapshot-required (attempt #(ballot/chosen! dir "counts" 1))))
            ;; A lagging c promises revision seven over the slot that
            ;; held one. An interruption must leave its old head readable.
            (let [call (:call (last peers)) req (assoc late :voter "c")]
              (assert (:state (call (assoc req :op :prepare :revision 7))))
              (assert (= initial (get-in (call (dissoc (assoc req :op :head) :revision :number))
                                         [:state :value])))
              (assert (:expired (call (assoc req :op :prepare :number 1000))))
              ;; A displaced suffix must not be counted as an empty vote.
              (let [read (assoc (dissoc req :number) :op :inspect :revision 3 :through 4)]
                (assert (= [] (:tail (call read))))
                (assert (:expired (call (assoc read :revision 4))))))
            (assert (= :resnapshot-required (attempt #(pub/follow! dir feed copy green 2))))
            (let [test-pair (fn [pair]
                              (let [d (via peers pair)]
                                (assert (= :resnapshot-required (attempt #(ballot/history! d "counts" 4 2))))
                                (assert (= [6 7] (mapv :revision (:entries (ballot/history! d "counts" 5 2)))))
                                true))
                  proof (model/forall (model/gen-elements [[0 1] [1 2] [2 0]]) test-pair {})]
              (assert (= :proven-bounded (:modality proof)))
              (assert (= 3 (:tried proof))))
            (let [base (pub/seed! dir feed copy green 4)]
              (assert (= base (pub/seed! dir feed copy green 4)))
              (assert (= {"free" 0 "busy" 1} (:counts base)))
              (assert (= 7 (get-in base [:cursor :position])))
              (assert (= :resnapshot-required (attempt #(pub/changes! dir feed copy green nil 1))))
              (edit! 8)
              (assert (= 8 (:position (pub/publish! dir feed copy green src view [] nil))))
              (assert (= [{"busy" -1 "free" 1}]
                         (mapv :changes (pub/changes! dir feed copy green (:cursor base) 1))))
              (assert (= 0 (:pending (pub/follow! (via peers [0 1]) feed out blue 2))))
              (assert (= (sub/page! out feed 7 1) (sub/page! copy feed 7 1))))
            ;; Copying only the identity facts cannot restore a voter.
            (let [replica (open "partial" ballot/schema)]
              (try
                (d/transact! replica [{:db/id -1 :ballot/key "identity" :ballot/state [(:id group) "b" 2]}])
                (assert (= :missing-voter-state (attempt #(ballot/enroll! replica group "b"))))
                (assert (= :missing-voter-state
                           (attempt #(ballot/respond! replica (assoc late :op :prepare)))))
                (finally (d/close! replica))))))))
    (finally
      (doseq [c [src view out copy]] (d/close! c))
      (doseq [n (into names ["src" "view" "out" "copy" "partial"]) ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root n ext))))))
