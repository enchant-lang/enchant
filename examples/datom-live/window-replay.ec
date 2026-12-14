(ns example.window-replay
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.apply :as log]
            [datom.change.dbsp.grouped :as g] [datom.change.dbsp.subscription :as sub]
            [ec.system.cluster :as wire]))

;; Same 16 outputs. Compare full recovery with a snapshot plus two
;; changes. Each trial starts on an independently enrolled fresh store.
(def root (store/fresh-path ".replay"))
(defn open [suffix schema]
  (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) schema))
(defn clear! [suffix]
  (doseq [ext ["" ".blobs"]] (ec.io.files/rm-rf (str root suffix ext))))
(def policy (a/causal-plan "desk" {:owner :register :status :register}))
(def query (g/plan policy "availability" :owner :status))
(def feed (sub/plan query "counts" ["busy" "free"]))
(defn now [] (ec.core.time/monotonic-time :microsecond))

(defn trial! [publisher base tip]
  (let [fresh (open "new" sub/schema)
        token (log/handoff! fresh "counts" 0 nil "copy")
        n (get base :position 0)]
    (try
      (let [start (now)
            snapshot (when base (wire/encode-wire (sub/snapshot! publisher feed n)))
            page (wire/encode-wire (sub/page! publisher feed n 64))
            _ (sub/seed! fresh token feed base (when snapshot (wire/decode-wire snapshot)) 64)
            ack (sub/accept-page! fresh token feed (wire/decode-wire page))
            elapsed (- (now) start)
            wal (:wal-bytes (disk/stats (:store fresh)))
            checkpoint (:bytes (disk/checkpoint! (:store fresh)))]
        (assert (= tip ack))
        (assert (= (sub/snapshot! publisher feed (:position tip))
                   (sub/snapshot! fresh feed (:position tip))))
        (assert (= (sub/page! publisher feed n 64) (sub/page! fresh feed n 64)))
        {:base n :us elapsed :wire (+ (ec.data.bytes/size page)
                                      (if snapshot (ec.data.bytes/size snapshot) 0))
         :wal wal :checkpoint checkpoint})
      (finally (d/close! fresh) (clear! "new")))))

;; Each temporary store is disposable because the original is still
;; available. Only the preceding window supplies the seed for the next.
(defn rotate! [out cursors base snapshot]
  (let [reader (open "slot" sub/schema)
        token (log/handoff! reader "counts" 0 nil (str "reader-" base))
        cursor (nth cursors base)
        end (+ base 2)]
    (try
      (sub/seed! reader token feed cursor snapshot 2)
      (let [ack (sub/accept-page! reader token feed (sub/page! out feed base 2))
            cut (sub/snapshot! reader feed end)
            size (:bytes (disk/checkpoint! (:store reader)))]
        (assert (= ack (nth cursors end)))
        (assert (= (sub/snapshot! out feed end) cut))
        (assert (= ack (:cursor (sub/replacement feed ack cut))))
        (assert (= (sub/confirmed-changes! out feed cursor ack 2)
                   (sub/confirmed-changes! reader feed cursor ack 2)))
        (when (< end 16)
          (assert (= :window-full
                     (try (sub/accept-page! reader token feed (sub/page! out feed end 1))
                          (catch e (:kind (ex-data e)))))))
        (println :through end :checkpoint size :keys (:keys (disk/stats (:store reader))))
        cut)
      (finally (d/close! reader) (clear! "slot")))))

(let [source (open "source" a/schema) view (open "view" g/schema)
      out (open "out" sub/schema) writer (log/handoff! out "counts" 0 nil "writer")]
  (try
    (let [cursors
          (reduce (fn [xs i]
                    (let [ops [["Ada" :status :put (if (even? i) "free" "busy")]]]
                      (a/accept! source policy
                        (a/prepare (d/db source) policy (str "edit" i)
                          (if (zero? i) (conj ops ["visit" :owner :put "Ada"]) ops)))
                      (g/advance! source view query 8 16384 nil)
                      (sub/advance! out writer feed source view [] nil)
                      (conj xs (:cursor (sub/next-change! out feed (peek xs))))))
                  [nil] (range 16))]
      (if (= "1" (ec.sys/env "DATOM_ROTATIONS"))
        (reduce (fn [snapshot i] (rotate! out cursors (* 2 i) snapshot)) nil (range 8))
        (doseq [round (range 5) base (if (even? round) [0 14] [14 0])]
          (println round (trial! out (nth cursors base) (last cursors))))))
    (finally
      (doseq [c [source view out]] (d/close! c))
      (doseq [name ["source" "view" "out"]] (clear! name)))))
