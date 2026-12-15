(ns datom.publication-batch-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [datom.change.dbsp.publication :as pub] [datom.replica.ballot :as ballot]))

(def root (store/fresh-path ".batch"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def feed (sub/plan (g/plan policy "availability" :owner :status) "counts" ["busy"]))
(def names ["a" "b" "c"])
(def group (ballot/window-group "test" names 10))
(defn attempt [f] (try (f) (catch e (:kind (ex-data e)))))

(defn decision [prior i]
  (let [parent (if prior (get-in prior [:page :rows 0 3]) (:id feed))
        hash (a/digest [i])
        totals [(mod i 2)]
        prefix (a/digest [parent i hash totals])]
    {:group (:id group) :publication :counts.v1 :revision i
     :page {:subscription (:id feed) :parent parent :after (dec i)
            :rows [[i hash totals prefix]]}}))

(let [stores (mapv #(open % ballot/schema) names)
      peers (mapv ballot/local stores names)
      dir (ballot/directory group peers)
      pages (mapv :page (rest (reductions decision nil (range 1 11))))
      initial (subvec pages 0 8)]
  (try
    (doseq [i (range 3)] (ballot/enroll! (nth stores i) group (nth names i)))
    (reduce (fn [prev i] (ballot/decide! dir "counts" prev (decision prev i))) nil (range 1 11))
    (let [small (open "small" sub/schema)
          token (log/handoff! small "counts" 0 nil "small")]
      (try
        (sub/seed! small token feed nil nil 2)
        (assert (= :window-full (attempt #(pub/follow! dir feed small token 10))))
        (assert (zero? (:position (sub/mirror-cursor! small token feed))))
        (assert (= 8 (:pending (pub/follow! dir feed small token 2))))
        (finally (d/close! small))))
    (let [out (open "copy" sub/schema)
          owner (log/handoff! out "counts" 0 nil "old")
          token (log/handoff! out "counts" 0 owner "new")
          start (d/basis-t (d/db out))
          apply-pages #(sub/accept-chosen! out token feed 0 %)]
      (try
        (assert (= :writer-fenced (attempt #(sub/accept-chosen! out owner feed 0 initial))))
        (assert (= :invalid-page (attempt #(apply-pages (subvec pages 0 9)))))
        (assert (= :invalid-row (attempt #(apply-pages (assoc-in initial [7 :rows 0 2] [9])))))
        (assert (= :diverged (attempt #(apply-pages (assoc-in initial [7 :parent] "wrong")))))
        (assert (= :invalid-page (attempt #(apply-pages (assoc-in initial [7 :after] 3)))))
        (assert (= start (d/basis-t (d/db out))))
        ;; Simulate losing the sync reply for the first transaction.
        (let [sync store/sync! path (:path (store/identity-of (:store out)))]
          (with-redefs [store/sync! (fn [s]
                                      (sync s)
                                      (when (and (= path (:path (store/identity-of s)))
                                                 (> (d/basis-t (d/db out)) start))
                                        (throw (ex-info "Lost receipt" {:kind :interrupted}))))]
            (assert (= :interrupted (attempt #(pub/follow! dir feed out token 10))))))
        (assert (= (inc start) (d/basis-t (d/db out))))
        (assert (= :position-changed (attempt #(apply-pages initial))))
        (finally (d/close! out)))
      (let [copy (open "copy" sub/schema)
            replacement (ballot/directory group [(last peers) (second peers)])
            basis (d/basis-t (d/db copy))]
        (try
          (assert (= 8 (:position (sub/mirror-cursor! copy token feed))))
          (assert (= (mapv #(get-in % [:rows 0]) initial) (:rows (sub/page! copy feed 0 8))))
          (let [result (pub/follow! replacement feed copy token 10)]
            (assert (= {:cursor {:position 10 :prefix (get-in pages [9 :rows 0 3])} :pending 0} result))
            (assert (= result (pub/follow! dir feed copy token 10)))
            (assert (= (inc basis) (d/basis-t (d/db copy))))
            (assert (= (mapv #(if (odd? %) {"busy" 1} {"busy" -1}) (range 1 11))
                       (mapv :changes (pub/changes! dir feed copy token nil 10)))))
          (finally (d/close! copy)))))
    (finally
      (doseq [c stores] (d/close! c))
      (doseq [n (conj names "copy" "small") ext ["" ".blobs"]] (ec.io.files/rm-rf (str root n ext))))))
