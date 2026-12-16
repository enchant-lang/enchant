(ns test.ec.compiler.ordered-replay
  (:require [logic.lean :as lean] [logic.kernel :as kernel] [logic.kernel.bundle :as bundle-keys]))

(def prop [:sort :zero])
(def claim [:pi prop [:pi [:var 0] [:var 1]]])
(def proof [:lambda prop [:lambda [:var 0] [:var 0]]])
(def bad [:lambda prop [:lambda [:var 0] [:var 1]]])
(defn uses [name] [:let claim [:const [name] []] claim])
(def rows [["A" proof] ["B" bad] ["C" proof] ["D" [:const ["A"] []]]
           ["E" [:const ["B"] []]] ["F" [:const ["D"] []]] ["G" proof]
           ["H" proof (uses "G")] ["I" bad] ["J" proof (uses "I")]
           ["K" [:const ["L"] []]] ["L" proof]])
(def path (str (ec.sys/tmp-dir) "/ordered-" (ec.sys/pid) "-" (ec.sys/unique-id) ".ndjson"))

(defn run [width limit]
  (let [events (atom [])
        result (kernel/audit-file path {} limit #(swap! events conj %) width)]
    [result @events]))

(defn bundle [paths width limit]
  (let [events (atom [])
        result (kernel/replay-bundle paths {} limit #(swap! events conj %) width)]
    [result @events]))

(try
  (ec.io.files/write path
    (lean/encode (reduce (fn [g row]
                           (let [[name term goal] row]
                             (lean/propose g [name] [] (or goal claim) term)))
                         (lean/empty-graph) rows)))
  (let [[summary events :as serial] (run 1 30000)]
    (assert (= [:unverified 7 3 2] (mapv #(get summary %) [:status :checked :failed :dependent])))
    (assert (= [:checked :failed :checked :checked :dependent :checked :checked
                :checked :failed :dependent :failed :checked] (mapv :status events)))
    (assert (= ["I"] (:dependency (nth events 9))))
    (assert (= :unknown-constant (:reason (nth events 10))))
    (doseq [width [2 3 4 8]]
      (assert (= serial (run width 30000)))))
  (let [serial (run 1 1)]
    (assert (= :reduction-budget (get-in serial [1 7 :reason])))
    (assert (= serial (run 4 1))))
  (doseq [n [0 9 nil]]
    (assert (= :worker-count (try (run n 30000) (catch Exception e (:reason (ex-data e)))))))
  (assert (= :sink
             (try (kernel/audit-file path {} 30000
                    (fn [_] (throw (ex-info "Sink aborted" {:reason :sink}))) 4)
                  (catch Exception e (:reason (ex-data e))))))
  (let [[r events :as failure] (bundle [path] 1 30000)]
    (assert (= [:unverified :conclusion ["B"]] [(:status r) (:reason r) (:declaration r)]))
    (assert (= [["A"]] (mapv :name events)))
    (doseq [n [2 4 8]] (assert (= failure (bundle [path] n 30000)))))
  (ec.io.files/write path
    (lean/encode (reduce (fn [g [name term goal]]
                           (lean/propose g [name] [] (or goal claim) term))
                         (lean/empty-graph) (mapv #(nth rows %) [0 2 3 5 6 7]))))
  (let [paths [path path]
        [r events :as serial] (bundle paths 1 30000)]
    (assert (= [:checked 6 6] [(:status r) (:checked r) (:reused r)]))
    (assert (= 12 (count events)))
    (doseq [n [2 3 4 8]] (assert (= serial (bundle paths n 30000))))
    (assert (= (bundle paths 1 1) (bundle paths 4 1)))
    (assert (= :worker-count (:reason (first (bundle paths 9 30000)))))
    (assert (= :sink (:reason (kernel/replay-bundle paths {} 30000
                                (fn [_] (throw (ex-info "Sink aborted" {:reason :sink}))) 4)))))
  (finally (ec.io.files/rm-rf path)))

;; Even restoring the original function before the callback returns
;; cannot make a mixed generation safe to publish or reuse.
(defn selected [x] x)
(def saved selected)
(defn replace-and-restore! []
  (def selected identity)
  (def selected saved))

(let [paths ["tests/fixtures/lean/garden.ndjson"]
      run (kernel/incremental {} 30000)
      counts (fn [] (let [r (run paths)]
                      [(:status r) (:checked r) (:restored r)]))
      cold [:checked 26 0] warm [:checked 24 2]
      once (fn []
             (let [changed (atom false)]
               (fn [_] (when-not @changed
                         (reset! changed true)
                         (replace-and-restore!)))))]
  (assert (= cold (counts)))
  (assert (= warm (counts)))
  (replace-and-restore!)
  (assert (identical? saved selected))
  (assert (= cold (counts)))
  (assert (= warm (counts)))
  (let [r (run paths (once))]
    (assert (= [:unverified :bindings-changed] [(:status r) (:reason r)])))
  (assert (= cold (counts)))
  (assert (= :bindings-changed (:reason (kernel/replay-bundle paths {} 30000 (once) 4))))
  (assert (= :bindings-changed
             (try (kernel/audit-file (first paths) {} 30000 (once) 4)
                  (catch Exception e (:reason (ex-data e)))))))

;; Structural accounting cannot supply an earlier admission.
(let [p "tests/fixtures/lean/fieldless.ndjson"
      report (bundle-keys/footprint [p p])]
  (assert (= [12 2 136 12 68 6 74 8388534 false]
             (mapv #(get report %) [:distinct-names :proofs :signature-nodes :proof-nodes
                                    :signature-slots :proof-slots
                                    :retained :available :compiler-proof-authority])))
  (assert (= [74 0] (mapv :added (:files report))))
  (assert (= [0 2] (mapv :repeated-proofs (:files report))))
  (assert (not (contains? report :status)))
  (assert (= :paths (try (bundle-keys/footprint []) (catch Exception e (:reason (ex-data e)))))))

;; Both bodies occur inside the statement. Empty suffixes must still
;; distinguish their roots, including on a warm replay.
(let [goal [:let claim proof claim]
      encode (fn [body] (lean/encode (lean/propose (lean/empty-graph) ["Shared"] [] goal body)))
      file (str path ".second")]
  (try
    (ec.io.files/write path (encode proof))
    (ec.io.files/write file (encode claim))
    (let [report (bundle-keys/footprint [path file])]
      (assert (= [2 0] [(:proofs report) (:proof-nodes report)])))
    (doseq [width [1 4]]
      (let [[good events] (bundle [path path] width 30000)
            [failure _] (bundle [path file] width 30000)]
        (assert (= [:checked :reused] (mapv :status events)))
        (assert (= :checked (:status good)))
        (assert (= [:unverified :conclusion] [(:status failure) (:reason failure)]))))
    (finally (ec.io.files/rm-rf file) (ec.io.files/rm-rf path))))

;; A separate decoder checks the cutoffs between single rows, pairs
;; and triples, including a leftover row before a nonnumeric cell.
(let [base 1048576
      row (fn [t a b] (+ (* (+ (* t base) a) base) b))
      digit (fn [d]
              (if (< d 262144) [:var (- d 16)]
                (row (quot d 262144) (mod (quot d 512) 512) (mod d 512))))
      unpack (fn [v]
               (cond
                 (not (int? v)) [v]
                 (< v (* base base)) [(digit (quot v base)) (digit (mod v base))]
                 (< v (* 4 base base)) [v]
                 :else [(digit (quot v (* base base))) (digit (mod (quot v base) base))
                        (digit (mod v base))]))
      sample [[:var 0] [:var 262127] [:var 262128] (row 1 0 0) (row 3 511 511)
              (row 2 512 0) (row 2 0 512) (row 3 1048575 1048575) [:const ["A"] []]]]
  (doseq [x sample y sample z sample]
    (let [rows [x y z]]
      (assert (= rows (vec (mapcat unpack (bundle-keys/compact rows)))))))
  (assert (= [1152921504606846975] (bundle-keys/compact (vec (repeat 3 (row 3 511 511)))))))
