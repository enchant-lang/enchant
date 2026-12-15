(ns datom.repair-align-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as r]
            [ec.system.cluster :as wire]))

(def p (a/causal-plan "company" {:hours :counter}))
(def root (store/fresh-path ".align"))
(defn open [s] (d/connect-with (disk/open (str root s) {:layout :paged-ranges}) r/schema))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn position [dst epoch]
  (d/entity (d/db dst) [:sync/source (r/endpoint p "source" epoch)]))
(defn resolver [serve] (fn [_ _] serve))
(defn align [dst serve n] (r/align! dst p (resolver serve) "source" 1 n 8192))
(defn serve [c epoch] (r/serve c p "source" epoch))
(let [src (open "source") fork (open "fork") reordered (open "other")
      handler (serve src 1)
      edits (mapv (fn [n] (a/prepare (d/db src) p (str n) [["job" :hours :add n]])) [1 2 4 8])]
  (try
    (doseq [e edits] (a/accept! src p e))
    (doseq [i [0 1 3]] (a/accept! fork p (nth edits i)))
    (doseq [i [1 0 2]] (a/accept! reordered p (nth edits i)))
    (let [dst (open "target") seen (atom [])
          record (fn [req] (swap! seen conj req) (handler req))
          tamper (fn [req] (wire/encode-wire (assoc (wire/decode-wire (handler req)) 5 "other")))
          allowed (atom nil)
          revoke (fn [req] (reset! allowed nil) (handler req))]
      (try
        (doseq [e (take 3 edits)] (a/accept! dst p e))
        (doseq [n [0 4]] (assert (= :invalid-prefix (refused #(align dst record n)))))
        (assert (empty? @seen))
        ;; Same initial two edits, different boundary. Then same set in
        ;; a different order. Neither can prove the proposed prefix.
        (assert (= :diverged (refused #(align dst (serve fork 1) 3))))
        (assert (= :diverged (refused #(align dst (serve reordered 1) 3))))
        (assert (= :bad-page (refused #(align dst tamper 3))))
        (reset! allowed revoke)
        (assert (= :revoked (refused #(r/align! dst p (fn [_ _] @allowed) "source" 1 3 8192))))
        (assert (nil? (position dst 1)))
        (let [t (d/basis-t (d/db dst)) result (align dst record 3)]
          (assert (= [3 1 3] [(:through result) (:pending result) (:skipped result)]))
          (assert (= [[(r/endpoint p "source" 1) 2 (:sync/prefix (a/entry (d/db dst) p 2)) 1 8192]] @seen))
          (assert (= (inc t) (d/basis-t (d/db dst))))
          (assert (= 4 (:sync/observed-high (position dst 1))))
          (assert (= 3 (:high (a/head (d/db dst) p)))))
        (finally (d/close! dst))))
    (let [dst (open "target")]
      (try
        (assert (= 3 (:sync/through (position dst 1))))
        (assert (= :invalid-prefix (refused #(align dst handler 3))))
        (let [result (r/round! dst p (resolver handler) "source" 1 4 8192)]
          (assert (= 1 (count (:changes result))))
          (assert (= 15 (:value (a/inspect (d/db dst) p "job" :hours)))))
        ;; An earlier receipt pins the other source's order. A later
        ;; matching local prefix cannot overwrite that receipt.
        (r/round! dst p (resolver (serve reordered 2)) "source" 2 1 8192)
        (assert (= :diverged (refused #(r/align! dst p (resolver (serve src 2)) "source" 2 3 8192))))
        (assert (= 1 (:sync/through (position dst 2))))
        ;; The first probe saw four source edits. Another matching
        ;; boundary cannot excuse a smaller reported high-water mark.
        (assert (= 1 (:skipped (r/align! dst p (resolver (serve src 4)) "source" 4 1 8192))))
        (assert (= :source-regressed
                   (refused #(r/align! dst p (resolver (serve fork 4)) "source" 4 2 8192))))
        (assert (= 1 (:sync/through (position dst 4))))
        ;; Another worker wins the cursor while the probe is in flight.
        (let [real (serve src 3)
              delayed (fn [req]
                        (r/round! dst p (resolver real) "source" 3 1 8192)
                        (real req))]
          (assert (= :cursor-changed
                     (refused #(r/align! dst p (resolver delayed) "source" 3 4 8192))))
          (assert (= 1 (:sync/through (position dst 3))))
          (assert (= 3 (:skipped (r/align! dst p (resolver real) "source" 3 4 8192)))))
        (finally (d/close! dst))))
    (finally
      (doseq [c [src fork reordered]] (d/close! c))
      (doseq [name ["source" "fork" "other" "target"] ext ["" ".blobs"]]
        (ec.io.files/rm-rf (str root name ext))))))
