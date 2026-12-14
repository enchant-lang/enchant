(ns datom.repair-test
  (:require [datom :as d] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [ec.runtime.cluster :as wire]))
(def p (a/plan "desk" {:hours :counter}))
(def root (str (ec.sys/tmp-dir) "/verify-repair-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn open [suffix] (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) r/schema))
(defn refused? [kind f] (try (f) false (catch e (= kind (:kind (ex-data e))))))
(let [x (open "x") y (open "y") handler (r/serve x p "x" 1)
      allowed (atom nil) resolve (fn [_ _] @allowed)
      fetch (fn [] (r/round! y p resolve "x" 1 2 4096))]
  (try
    (doseq [i (range 3)]
      (a/accept! x p (a/prepare (d/db x) p (str i) [["x" :hours :add 1]])))
    (reset! allowed (fn [req] (reset! allowed nil) (handler req)))
    (assert (refused? :revoked fetch))
    (reset! allowed (fn [req] (wire/encode-wire (assoc (wire/decode-wire (handler req)) 5 "bad"))))
    (assert (refused? :bad-page fetch))
    (reset! allowed handler)
    (assert (refused? :budget-too-small #(r/round! y p resolve "x" 1 1 512)))
    (assert (refused? :bad-request #(r/round! y p resolve "x" 2 1 4096)))
    (assert (= 0 (:high (a/head (d/db y) p))))
    (assert (= 1 (:pending (fetch))))
    ;; Same authenticated epoch, still exactly the accepted prefix, but a
    ;; formerly advertised tail has disappeared. This cannot mean caught up.
    (reset! allowed (fn [[key i prefix _ _]] (wire/encode-wire [key i prefix i [] prefix])))
    (assert (refused? :source-regressed fetch))
    (reset! allowed handler)
    (assert (= 0 (:pending (fetch))))
    (assert (empty? (:changes (fetch))))
    (assert (= 3 (:value (a/inspect (d/db y) p "x" :hours))))
    (finally
      (d/close! x) (d/close! y)
      (doseq [suffix ["x" "y" "x.blobs" "y.blobs"]] (ec.io.fs/rm-rf (str root suffix))))))

;; Compare the same retained history under two frame budgets. A new
;; authorized generation starts from zero but changes no existing value.
(let [source (open "src") slow (open "single") fast (open "batch")
      current (atom (r/serve source p "src" 1))
      resolve (fn [_ _] @current)
      now (fn [] (ec.lang.time/monotonic-time :millisecond))
      pump (fn [dst limit epoch]
             (let [start (now)]
               (loop [pages 0 bytes 0]
                 (let [result (r/round! dst p resolve "src" epoch limit 32768)
                       total (+ bytes (:bytes result))]
                   (assert (<= (:bytes result) 32768))
                   (if (zero? (:pending result))
                     [(inc pages) total (- (now) start)]
                     (recur (inc pages) total))))))]
  (try
    (doseq [i (range 12)]
      (a/accept! source p (a/prepare (d/db source) p (str i) [["job" :hours :add (dec i)]])))
    (let [single (pump slow 1 1) batch (pump fast 12 1)]
      (assert (= 12 (first single)))
      (assert (= 1 (first batch)))
      (assert (< (second batch) (second single)))
      (println "Cold repair [pages bytes ms]" single batch))
    (reset! current (r/serve source p "src" 2))
    (assert (refused? :bad-request #(pump fast 1 1)))
    (assert (= 1 (first (pump fast 12 2))))
    (a/accept! source p (a/prepare (d/db source) p "late" [["job" :hours :add -54]]))
    (println "One late contribution" (pump fast 12 2))
    (assert (= 0 (:value (a/inspect (d/db fast) p "job" :hours))))
    (let [tick (r/service fast p (fn [] [["src" 2]]) resolve 2 4096)
          out (atom [])]
      (r/run! tick 1 #(seq @out) #(swap! out conj %))
      (assert (= :ok (:status (ffirst @out)))))
    (finally
      (doseq [c [source slow fast]] (d/close! c))
      (doseq [name ["src" "single" "batch"] ext ["" ".blobs"]] (ec.io.fs/rm-rf (str root name ext))))))

(let [ok {:peer ["x" 1] :status :ok :through 3 :pending 0}
      waiting {:peer ["x" 1] :status :waiting}
      first-view (r/progress nil [ok])
      stalled (r/progress first-view [waiting])
      removed (r/progress stalled [])]
  (assert (:caught-up first-view))
  (assert (empty? (:delta (r/progress first-view [ok]))))
  (assert (not (:caught-up stalled)))
  (assert (= [-1 1] (mapv first (:delta stalled))))
  (assert (not (:caught-up removed)))
  (assert (= [-1] (mapv first (:delta removed)))))
