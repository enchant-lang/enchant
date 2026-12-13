(ns ec.data.ranges-test (:require [ec.data.durable :as d] [ec.data.store :as legacy]))

(defn temp [] (str (ec.sys/tmp-dir) "/range-test-" (ec.sys/pid) "-" (ec.sys/unique-id)))
(defn name-of [i] (str "key-" (+ 100000 i)))
(def value (apply str (repeat 1024 "x")))
(defn validate [h ref]
  (assert (= (count ref) (:keys (d/stats h))))
  (assert (= (mapv vec ref) (d/range h nil nil)))
  (let [back (atom [])]
    (d/visit h nil nil true (fn [k v] (swap! back conj [(ec.data.bytes/to-string k) (ec.data.bytes/to-string v)]) true))
    (assert (= (vec (reverse (mapv vec ref))) @back)))
  (doseq [i [0 1 60 62 63 90 125 191 240 299 397]]
    (assert (= (get ref (name-of i)) (d/get h (name-of i))))))

(let [dir (temp) h (d/open dir {:layout :ranges}) ref (atom (sorted-map))
      apply-ops (fn [ops]
                  (d/commit! h ops)
                  (doseq [[tag k v] ops]
                    (if (= tag :put) (swap! ref assoc k v) (swap! ref dissoc k))))]
  (try
    (apply-ops (mapv (fn [i] [:put (name-of i) (str value i)]) (range 300)))
    (let [initial (d/checkpoint! h)]
      (validate h @ref)
      (assert (= 300 (:entries (d/verify-ranges! h))))
      (apply-ops [[:put (name-of 90) "short"]])
      (let [changed (d/checkpoint! h)]
        (assert (< (* 3 (:written changed)) (:written initial)))))
    (doseq [round (range 12)]
      (apply-ops (mapv (fn [j]
                         (let [i (mod (+ (* 151 round) (* 37 j)) 398) k (name-of i)]
                           (if (zero? (mod (+ i round) 3)) [:delete k]
                             [:put k (str round value j)]))) (range 29)))
      (validate h @ref)
      (d/checkpoint! h)
      (validate h @ref))
    (apply-ops [[:put "" "before"] [:put "zz" "after"]])
    (d/checkpoint! h)
    (let [seen (atom []) before @ref]
      (d/visit h nil nil false
        (fn [k v]
          (when (empty? @seen)
            (apply-ops [[:delete "zz"] [:put (name-of 191) "after"]])
            (d/checkpoint! h)
            (d/compact-ranges! h))
          (swap! seen conj [(ec.data.bytes/to-string k) (ec.data.bytes/to-string v)]) true))
      (assert (= (mapv vec before) @seen)))
    (assert (= 0 (:reclaimable-bytes (d/stats h))))
    (d/close h)
    (let [h2 (d/open dir)]
      (try
        (validate h2 @ref)
        (d/commit! h2 (mapv (fn [k] [:delete k]) (keys @ref)))
        (assert (zero? (:entries (d/checkpoint! h2))))
        (validate h2 (sorted-map))
        (d/put! h2 "new" "again")
        (d/checkpoint! h2)
        (assert (= "again" (d/get h2 "new")))
        (finally (d/close h2))))
    (finally (d/close h) (ec.io.fs/rm-rf dir))))

(doseq [target ["ec.snap" "ec.pages.1"]]
  (let [dir (temp) h (d/open dir {:layout :ranges})]
    (try
      (d/put! h "k" "value")
      (d/checkpoint! h)
      (d/close h)
      (let [fd (ec.io.fd/open (str dir "/" target) :rw)]
        (try (ec.io.fd/write-at fd 10 "!") (finally (ec.io.fd/close fd))))
      (assert (try (let [r (d/open dir)]
                     (try (d/get r "k") false (finally (d/close r))))
                   (catch e (= :range-corruption (:reason (ex-data e))))))
      (finally (d/close h) (ec.io.fs/rm-rf dir)))))

(doseq [[file expected] [["ec.snap" :missing-range-root] ["ec.wal" :missing-wal]]]
  (let [dir (temp) h (d/open dir {:layout :ranges})]
    (try
      (d/put! h "k" "value")
      (d/checkpoint! h)
      (d/close h)
      (ec.io.fs/rm (str dir "/" file))
      (doseq [[open reason] [[legacy/open :range-store] [d/open expected] [d/open expected]]]
        (assert (try (open dir) false
                     (catch e (= reason
                                 (:reason (ex-data e)))))))
      (assert (not (ec.io.fs/file? (str dir "/" file))))
      (finally (d/close h) (ec.io.fs/rm-rf dir)))))
