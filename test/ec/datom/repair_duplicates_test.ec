(ns datom.repair-duplicates-test
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [ec.dev.check.verify.model :as model] [ec.runtime.cluster :as wire]))

(def root (store/fresh-path ".duplicate"))
(def p (a/causal-plan "ledger" {:hours :counter}))
(defn open [suffix] (d/connect-with (disk/open (str root suffix) {:layout :paged-ranges}) r/schema))
(defn clear! [suffix]
  (doseq [ext ["" ".blobs"]] (ec.io.fs/rm-rf (str root suffix ext))))
(defn position [dst]
  (d/entity (d/db dst) [:sync/source (r/endpoint p "west" 1)]))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn pull [dst resolver] (r/round! dst p resolver "west" 1 3 8192))

;; Independent edits may already have arrived through another path.
;; Seed them in reverse order so the target chain cannot substitute for
;; the source chain. Check every subset with an independent cost oracle.
(defn check-subset [src edits serve early]
  (let [dst (open "subset") known (set early)]
    (try
      (doseq [i (reverse early)] (a/accept! dst p (nth edits i)))
      (let [start (d/basis-t (d/db dst))
            result (pull dst (fn [_ _] serve))
            steps (- (d/basis-t (d/db dst)) start)
            runs (count (filter #(not (contains? known (dec %))) early))
            prior (mapv #(contains? known %) [0 1 2])]
        (and (every? (fn [i]
                       (r/check-receipt! (d/db dst) p "west" 1
                         {:high i :prefix (a/prefix-at (d/db src) p i)} 3)) [1 2 3])
             (= steps (+ runs (- 3 (count early))))
             (= prior (mapv empty? (:changes result)))
             (= 3 (:through result) (:sync/through (position dst)) (:high (a/head (d/db dst) p)))
             (= (:prefix (a/head (d/db src) p)) (:sync/chain (position dst)))
             (= 7 (:value (a/inspect (d/db dst) p "task" :hours)))
             (empty? (:changes (pull dst (fn [_ _] serve))))
             (= steps (- (d/basis-t (d/db dst)) start))))
      (finally (d/close! dst) (clear! "subset")))))

(let [src (open "source") serve (r/serve src p "west" 1)
      edits (mapv (fn [n] (a/prepare (d/db src) p (str n) [["task" :hours :add n]])) [1 2 4])]
  (try
    (doseq [e edits] (a/accept! src p e))
    (let [cases [[] [0] [1] [2] [0 1] [0 2] [1 2] [0 1 2]]
          proof (model/forall (model/gen-elements cases) #(check-subset src edits serve %) {})]
      (assert (= :proven-bounded (:modality proof)))
      (assert (= 8 (:tried proof))))
    (let [dst (open "restart") count-calls (atom 0)
          tamper (fn [request]
                   (wire/encode-wire (assoc-in (wire/decode-wire (serve request)) [4 1 :nonce] "changed")))]
      (try
        (doseq [e (take 2 edits)] (a/accept! dst p e))
        (assert (= :invalid-envelope (refused #(pull dst (fn [_ _] tamper)))))
        (assert (nil? (position dst)))
        ;; Resolver disappears during preflight of the duplicate run.
        (assert (= :revoked (refused #(pull dst (fn [_ _] (when (< (swap! count-calls inc) 3) serve))))))
        (assert (nil? (position dst)))
        ;; Revoke immediately after the shared cursor transaction.
        (assert (= :revoked (refused #(pull dst (fn [_ _] (when (nil? (position dst)) serve))))))
        (assert (= 2 (:sync/through (position dst))))
        (assert (= 3 (:sync/observed-high (position dst))))
        (finally (d/close! dst))))
    (let [dst (open "restart")]
      (try
        (assert (= 2 (:sync/through (position dst))))
        (let [cut {:high 1 :prefix (a/prefix-at (d/db src) p 1)}
              verify (fn [epoch cut n] (r/check-receipt! (d/db dst) p "west" epoch cut n))]
          (assert (verify 1 cut 2))
          (assert (= :behind (refused #(verify 1 cut 1))))
          (assert (= :unverified-cut (refused #(verify 2 cut 2))))
          (assert (= :unverified-cut (refused #(verify 1 (assoc cut :high 2) 2))))
          (assert (= :unverified-cut (refused #(verify 1 (assoc cut :prefix (a/digest ["forged"])) 2)))))
        (let [reply (pull dst (fn [_ _] serve))]
          (assert (= 1 (count (:changes reply))))
          (assert (= 3 (:through reply)))
          (assert (= 7 (:value (a/inspect (d/db dst) p "task" :hours)))))
        (finally (d/close! dst) (clear! "restart"))))
    (let [dst (open "race")
          delayed (fn [req]
                    (let [frame (serve req)]
                      (r/round! dst p (fn [_ _] serve) "west" 1 1 8192)
                      frame))]
      (try
        (doseq [e edits] (a/accept! dst p e))
        (assert (= :cursor-changed (refused #(pull dst (fn [_ _] delayed)))))
        (assert (= 1 (:sync/through (position dst))))
        (assert (= [[] []] (:changes (pull dst (fn [_ _] serve)))))
        (assert (= 3 (:sync/through (position dst))))
        (finally (d/close! dst) (clear! "race"))))
    (finally (d/close! src) (clear! "source"))))
