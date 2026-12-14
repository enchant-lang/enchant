(ns datom.repair-test
  (:require [datom :as d] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [datom.replica.exchange :as exchange] [ec.system.cluster :as wire]))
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
    ;; A syntactically plausible page with a tampered second envelope
    ;; must neither apply its first edit nor pin an invented high water.
    (reset! allowed (fn [req]
                      (let [page (wire/decode-wire (handler req))]
                        (wire/encode-wire (assoc-in (assoc page 3 99) [4 1 :nonce] "mutated")))))
    (assert (refused? :invalid-envelope fetch))
    (assert (nil? (d/entity (d/db y) [:sync/source (r/endpoint p "x" 1)])))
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
      (doseq [suffix ["x" "y" "x.blobs" "y.blobs"]] (ec.io.files/rm-rf (str root suffix))))))

;; Compare the same retained history under two frame budgets. A new
;; authorized generation starts from zero but changes no existing value.
(let [source (open "src") slow (open "single") fast (open "batch")
      current (atom (r/serve source p "src" 1))
      resolve (fn [_ _] @current)
      now (fn [] (ec.core.time/monotonic-time :millisecond))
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
      (doseq [name ["src" "single" "batch"] ext ["" ".blobs"]] (ec.io.files/rm-rf (str root name ext))))))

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

;; Lose the receiver between two edits. The source must not be able to
;; shrink or substitute its first edit on reopen, even at the same height.
(let [source (open "sender") fork (open "fork") receiver (open "receiver")
      handler (r/serve source p "sender" 1)
      interrupt (fn [_ _] (when (zero? (:high (a/head (d/db receiver) p))) handler))]
  (try
    (doseq [n [1 2]]
      (a/accept! source p (a/prepare (d/db source) p (str n) [["job" :hours :add n]])))
    (doseq [n [10 20]]
      (a/accept! fork p (a/prepare (d/db fork) p (str n) [["job" :hours :add n]])))
    (try
      (assert (refused? :revoked #(r/round! receiver p interrupt "sender" 1 2 8192)))
      (assert (= 1 (:value (a/inspect (d/db receiver) p "job" :hours))))
      (finally (d/close! receiver)))
    (let [again (open "receiver")
          short (fn [[key i hash _ _]] (wire/encode-wire [key i hash i [] hash]))
          pump (fn [f] (r/round! again p (fn [_ _] f) "sender" 1 2 8192))]
      (try
        (let [cursor (d/entity (d/db again) [:sync/source (r/endpoint p "sender" 1)])]
          (assert (= [1 2] [(:sync/through cursor) (:sync/observed-high cursor)])))
        (assert (refused? :source-regressed #(pump short)))
        (assert (refused? :diverged #(pump (r/serve fork p "sender" 1))))
        (assert (= 1 (:value (a/inspect (d/db again) p "job" :hours))))
        (assert (= 0 (:pending (pump handler))))
        (assert (= 3 (:value (a/inspect (d/db again) p "job" :hours))))
        (finally (d/close! again))))
    (finally
      (d/close! source)
      (d/close! fork)
      (doseq [suffix ["sender" "receiver" "fork"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root suffix ext))))))

;; A delayed empty page must not certify a stale cut after another
;; worker has committed a longer cursor for this peer.
(let [source (open "race-src") target (open "race-dst")
      serve (r/serve source p "src" 1)
      pump (fn [f] (r/round! target p (fn [_ _] f) "src" 1 1 4096))
      delayed (fn [req]
                (let [old (serve req)]
                  (a/accept! source p (a/prepare (d/db source) p "late" [["job" :hours :add 9]]))
                  (assert (= 1 (:through (pump serve))))
                  old))]
  (try
    (assert (refused? :cursor-changed #(pump delayed)))
    (assert (= 1 (:through (pump serve))))
    (finally
      (d/close! source) (d/close! target)
      (doseq [suffix ["race-src" "race-dst"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root suffix ext))))))

;; A queued local connection that never answers must time out without
;; advancing repair. Its eventual reply cannot satisfy the next pull.
(doseq [budget [nil 0 -1 15001 "1"]]
  (assert (refused? :exchange-failed #(exchange/page-client "unused" budget))))

(let [x (open "slow-source") y (open "standby")
      handler (r/serve x p "x" 1)
      path (str root ".sock")
      [status listener] (ec.io.net/listen-unix path :line)
      pull (fn [client] (r/round! y p (fn [_ _] client) "x" 1 2 4096))]
  (try
    (assert (= :ok status))
    (a/accept! x p (a/prepare (d/db x) p "one" [["x" :hours :add 1]]))
    ;; The socket is listening, but no process accepts this first poll.
    (assert (refused? :exchange-failed #(pull (exchange/page-client path 25))))
    (assert (= 0 (:high (a/head (d/db y) p))))
    (assert (nil? (d/entity (d/db y) [:sync/source (r/endpoint p "x" 1)])))
    (exchange/serve-page! handler listener)
    (a/accept! x p (a/prepare (d/db x) p "two" [["x" :hours :add 2]]))
    (let [job (Task/async #(exchange/serve-page! handler listener))
          result (pull (exchange/page-client path))]
      (assert (= :sent (Task/await job 15000)))
      (assert (= 2 (:through result)))
      (assert (= (a/head (d/db x) p) (a/head (d/db y) p))))
    (finally
      (ec.io.net/close listener)
      (ec.io.files/rm-rf path)
      (doseq [c [x y]] (d/close! c))
      (doseq [name ["slow-source" "standby"] suffix ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name suffix))))))

;; The next request uses the last committed gap even after a restart.
(let [x (open "adaptive-src") serve (r/serve x p "src" 1)
      limits (atom [])
      fetch (fn [req] (swap! limits conj (nth req 3)) (serve req))
      resolve (fn [_ _] fetch)
      pull (fn [c] (r/round! c p resolve "src" 1 [2 5] 16384))]
  (try
    (doseq [i (range 10)]
      (a/accept! x p (a/prepare (d/db x) p (str i) [["job" :hours :add 1]])))
    (let [y (open "adaptive")]
      (try
        (doseq [limit [[0 5] [3 2] [1 65] [1] [1 2 3] [1 nil]]]
          (assert (refused? :invalid-page-limit #(r/round! y p resolve "src" 1 limit 16384))))
        (assert (= 8 (:pending (pull y))))
        (finally (d/close! y))))
    (let [y (open "adaptive")
          tick (r/service y p (fn [] [["src" 1]]) resolve [2 5] 16384)]
      (try
        (assert (= [7 10 10] (mapv #(:through (first (tick %))) [1 2 3])))
        (assert (= [2 5 5 2] @limits))
        (assert (= 10 (:value (a/inspect (d/db y) p "job" :hours))))
        (finally (d/close! y))))
    (finally
      (d/close! x)
      (doseq [name ["adaptive-src" "adaptive"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))

;; Restore only the requested source prefix, even when the source advances.
(let [x (open "origin") origin ["src" 1] spare ["dst" 2]
      serve (r/serve x p "src" 1) requests (atom [])
      pages (fn [req] (swap! requests conj [(second req) (nth req 3)]) (serve req))
      restore (fn [y] (r/serve-restoring y p origin spare (fn [_ _] pages) 2 16384))
      confirmed (fn [f cut] (r/confirmed? p origin spare cut f))
      add (fn [c id] (a/accept! c p (a/prepare (d/db c) p id [["job" :hours :add 1]])))]
  (try
    (doseq [i (range 3)] (add x (str i)))
    (let [cut (a/head (a/snapshot! x p) p) y (open "spare")]
      (try
        (add y "local")
        (assert (refused? :bad-request #(r/confirmed? p origin ["dst" 1] cut (restore y))))
        (assert (empty? @requests))
        (assert (false? (confirmed (restore y) cut)))
        (assert (= 3 (:high (a/head (d/db y) p))))
        (finally (d/close! y)))
      (add x "next")
      (let [target (open "spare") f (restore target)]
        (try
          ;; Reject a false end hash before writing the last page.
          (let [direct (r/serve-restoring target p origin spare (fn [_ _] serve) 2 16384)]
            (assert (refused? :unverified-cut #(confirmed direct (assoc cut :prefix (:version p)))))
            (assert (refused? :source-regressed #(confirmed direct (assoc cut :high 5))))
            (assert (= 3 (:high (a/head (d/db target) p)))))
          ;; Background repair wins after the snapshot, before resolving
          ;; the network route. The capped request must still use [2 1].
          (let [once (atom true)
                resolve (fn [_ _]
                          (when @once
                            (reset! once false)
                            (r/round! target p (fn [_ _] serve) "src" 1 1 16384))
                          pages)
                racing (r/serve-restoring target p origin spare resolve 2 16384)]
            (assert (refused? :cursor-changed #(confirmed racing cut))))
          (assert (confirmed f cut))
          (assert (confirmed f cut))
          (assert (refused? :unverified-cut #(confirmed f (assoc cut :prefix (:version p)))))
          (assert (= [[0 2] [2 1]] @requests))
          (assert (= 4 (:value (a/inspect (d/db target) p "job" :hours))))
          (assert (confirmed f (a/head (a/snapshot! x p) p)))
          (assert (= [[0 2] [2 1] [3 1]] @requests))
          (assert (= 5 (:value (a/inspect (d/db target) p "job" :hours))))
          (finally (d/close! target)))))
    (finally
      (d/close! x)
      (doseq [name ["origin" "spare"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))
