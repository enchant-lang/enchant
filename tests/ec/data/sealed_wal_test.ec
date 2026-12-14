(ns ec.data.sealed-wal-test
  (:require [ec.data.durable :as d] [ec.data.ranges :as ranges] [ec.data.store :as old]
            [dev.verify.model :as model]))

(defn fresh [] (str (ec.sys/tmp-dir) "/sealed-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(def opts {:wal-mode :sealed})
(defn file! [dir f]
  (let [w (ec.io.fd/open (str dir "/ec.wal") :rw)]
    (try (f w) (finally (ec.io.fd/close w)))))
(defn refused? [dir]
  (try (d/close (d/open dir)) false (catch e true)))

;; Stop without running the sync-on-close path. Simulate complete,
;; truncated and zero-filled suffixes at several record boundaries.
(defn crash! [h] (ec.io.fd/close (:wal @(:state h))))
(defn suffix! [[layout damage]]
  (let [dir (fresh) h (d/open dir (assoc opts :layout layout))]
    (try
      (assert (= [nil nil] (d/get-many h ["a" "b"])))
      (d/put! h "a" "old" false)
      (d/sync! h)
      (let [end (+ 4096 (:wal-bytes (d/stats h)))]
        (d/commit! h [[:put "a" "new"] [:put "b" "new"]] false)
        (d/delete! h "a" false)
        (crash! h)
        (assert (contains? #{:range-store :sealed-wal} (try (old/open dir) nil (catch e (:reason (ex-data e))))))
        (file! dir (fn [w]
                     (case damage
                       :valid nil
                       :zero (ec.io.fd/write-at w end (ec.data.bytes/pack [:u64 0]))
                       :short (ec.io.fd/truncate w (+ end 12))
                       :bad-tail (ec.io.fd/write-at w (- (ec.io.fd/size w) 5) "Z"))))
        (let [r (d/open dir)]
          (try
            (assert (= :sealed (:wal-mode (d/stats r))))
            (assert (= [["a" "old"]] (d/range r nil nil)))
            (assert (= end (file! dir ec.io.fd/size)))
            (d/put! r "a" "winner" true)
            (d/put! r "b" "close" false)
            (finally (d/close r))))
        (let [r (d/open dir)]
          (try (= [["a" "winner"] ["b" "close"]] (d/range r nil nil))
               (finally (d/close r)))))
      (finally (ec.io.files/rm-rf dir)))))

(let [cases (vec (for [layout [nil :ranges :paged-ranges] damage [:valid :zero :short :bad-tail]]
                   [layout damage]))
      result (model/forall (model/gen-elements cases) suffix! {})]
  (assert (= :proven-bounded (:modality result)))
  (assert (= 12 (:tried result))))

;; Published data and metadata must fail closed. Even a valid-looking
;; short frame at the seal must not be treated as an uncommitted tail.
(doseq [fault [:seal :magic :payload :length :truncate :empty]]
  (let [dir (fresh) h (d/open dir opts)]
    (try
      (d/put! h "a" "old" true)
      (d/put! h "b" "second" true)
      (d/close h)
      (file! dir (fn [w]
                   (case fault
                     :seal (ec.io.fd/write-at w 4 "X")
                     :magic (ec.io.fd/write-at w 0 "ECWL")
                     :payload (ec.io.fd/write-at w 4109 "X")
                     :length (ec.io.fd/write-at w 4101 (ec.data.bytes/pack [:u32 9999]))
                     :truncate (ec.io.fd/truncate w (dec (ec.io.fd/size w)))
                     :empty (ec.io.fd/truncate w 0))))
      (let [n (file! dir ec.io.fd/size)]
        (assert (refused? dir))
        (assert (= n (file! dir ec.io.fd/size))))
      (finally (ec.io.files/rm-rf dir)))))

(doseq [layout [nil :ranges :paged-ranges]]
  (let [dir (fresh) h (d/open dir {:layout layout})]
    (try
      (d/put! h "a" "legacy" true)
      (d/close h)
      (assert (= :checkpoint-before-sealing
                 (try (d/open dir opts) nil (catch e (:reason (ex-data e))))))
      (let [r (d/open dir {:layout (or layout :paged-ranges)})]
        (d/checkpoint! r)
        (d/close r))
      (let [r (d/open dir (assoc opts :layout layout))]
        (assert (= "legacy" (d/get r "a")))
        (d/put! r "a" "before" true)
        (d/put! r "a" "after" false)
        ;; A death after snapshot publication must never replay only
        ;; the older "before" frame on top of the published snapshot.
        (let [stop (fn [_] (throw (ex-info "stop at drain" {:stop true})))]
          (with-redefs [d/drain-log! stop]
            (assert (try (d/checkpoint! r) false (catch e (:stop (ex-data e)))))))
        (crash! r))
      (let [r (d/open dir {:layout layout})]
        (assert (= "after" (d/get r "a")))
        (d/checkpoint! r)
        (assert (zero? (:wal-bytes (d/stats r))))
        (d/close r))
      (let [r (d/open dir)]
        (assert (= "after" (d/get r "a")))
        (d/close r))
      (finally (ec.io.files/rm-rf dir)))))

;; A writer can complete after staging the cut but before root publication.
(let [dir (fresh) h (d/open dir (assoc opts :layout :paged-ranges)) stage ranges/stage!]
  (try
    (d/put! h "a" "cut" false)
    (with-redefs [ranges/stage! (fn [& args]
                                 (let [v (apply stage args)]
                                   (d/put! h "a" "late" false) v))]
      (d/checkpoint! h))
    (crash! h)
    (let [r (d/open dir)]
      (try (assert (= "late" (d/get r "a"))) (finally (d/close r))))
    (finally (ec.io.files/rm-rf dir))))

;; Data may have reached disk when publication fails. The failed handle
;; cannot publish the suffix on close. If a new seal made it to disk
;; before an error, reopening must accept the entire group.
(doseq [phase [:before :after]]
  (let [dir (fresh) h (d/open dir opts) publish d/publish-end!]
    (try
      (d/put! h "stable" "yes" true)
      (d/commit! h [[:delete "stable"] [:put "new" "yes"]] false)
      (with-redefs [d/publish-end! (fn [wal end]
                                     (when (= :after phase) (publish wal end))
                                     (throw (ex-info "publication interrupted" {:stop true})))]
        (assert (try (d/sync! h) false (catch e (:stop (ex-data e))))))
      (assert (= :reopen-required (try (d/sync! h) nil (catch e (:reason (ex-data e))))))
      (d/close h)
      (let [r (d/open dir)]
        (try
          (assert (= [[(if (= phase :before) "stable" "new") "yes"]] (d/range r nil nil)))
          (finally (d/close r))))
      (finally (ec.io.files/rm-rf dir)))))

;; If retirement is durable but the old bytes still exist, the snapshot
;; alone covers the cut. Reopen must discard the obsolete WAL body.
(let [dir (fresh) h (d/open dir opts)]
  (try
    (d/put! h "a" "final" true)
    (with-redefs [d/drain-log! (fn [st]
                                 (d/publish-end! (:wal st) 4096)
                                 (throw (ex-info "stop after retirement" {:stop true})))]
      (assert (try (d/checkpoint! h) false (catch e (:stop (ex-data e))))))
    (crash! h)
    (assert (> (file! dir ec.io.fd/size) 4096))
    (let [r (d/open dir)]
      (try
        (assert (= 4096 (file! dir ec.io.fd/size)))
        (assert (= "final" (d/get r "a")))
        (finally (d/close r))))
    (finally (ec.io.files/rm-rf dir))))
