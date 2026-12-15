(ns ec.data.ranges-test (:require [ec.data.durable :as d] [ec.data.store :as legacy]
                                 [ec.data.ranges :as ranges]))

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
    (finally (d/close h) (ec.io.files/rm-rf dir))))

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
      (finally (d/close h) (ec.io.files/rm-rf dir)))))

(doseq [[file expected] [["ec.snap" :missing-range-root] ["ec.wal" :missing-wal]]]
  (let [dir (temp) h (d/open dir {:layout :ranges})]
    (try
      (d/put! h "k" "value")
      (d/checkpoint! h)
      (d/close h)
      (ec.io.files/rm (str dir "/" file))
      (doseq [[open reason] [[legacy/open :range-store] [d/open expected] [d/open expected]]]
        (assert (try (open dir) false
                     (catch e (= reason
                                 (:reason (ex-data e)))))))
      (assert (not (ec.io.files/file? (str dir "/" file))))
      (finally (d/close h) (ec.io.files/rm-rf dir)))))

;; Long fences can diverge before, at or beyond the inline prefix.
(let [dir (temp) h (d/open dir {:layout :ranges})
      prefix "01234567890123456789"
      keys (mapv (fn [i] (str (if (< i 260) prefix "98765432109876543210") (+ 1000 i))) (range 520))]
  (try
    (d/commit! h (mapv (fn [k] [:put k k]) keys))
    (d/checkpoint! h)
    (doseq [k keys] (assert (= k (d/get h k))))
    (doseq [k ["" "01234" prefix (str prefix "0") "5" "98765432109876543210" "z"]]
      (assert (nil? (d/get h k))))
    (d/commit! h [[:put prefix "insert"] [:delete (nth keys 128)]])
    (d/checkpoint! h)
    (assert (= "insert" (d/get h prefix)))
    (assert (nil? (d/get h (nth keys 128))))
    (assert (= 520 (:entries (d/verify-ranges! h))))
    (finally (d/close h) (ec.io.files/rm-rf dir))))

;; Corruption while a decoded page is warm must still be detected.
(doseq [[file offset] [["ec.pages.1" 10] ["ec.snap" 72]]]
  (let [dir (temp) h (d/open dir {:layout :ranges})]
    (try
      (d/put! h "a" "value")
      (d/checkpoint! h)
      (dotimes [_ 2] (assert (= "value" (d/get h "a"))))
      (let [fd (ec.io.fd/open (str dir "/" file) :rw)]
        (try (ec.io.fd/write-at fd offset "!") (finally (ec.io.fd/close fd))))
      (doseq [probe [#(d/get h "a") #(d/verify-ranges! h) #(d/compact-ranges! h)]]
        (assert (try (probe) false (catch e (= :range-corruption (:reason (ex-data e)))))))
      (finally (d/close h) (ec.io.files/rm-rf dir)))))

;; Touch every page so the incremental merge and the row-at-a-time
;; compactor must produce identical page boundaries and encoded bytes.
(defn page-data [h]
  (let [snap (:snap @(:state h))]
    (mapv (fn [i] (nth (first (ranges/rows snap i)) 3)) (range (:blocks snap)))))

(doseq [layout [:ranges :paged-ranges]]
  (let [dir (temp) h (d/open dir {:layout layout})
        huge (apply str (repeat 64 value))
        initial (into (sorted-map) (map (fn [i] [(name-of i) (if (= i 256) huge "v")])) (range 385))
        expected (-> initial (dissoc (name-of 63) (name-of 383))
                     (assoc "" "first" "a" "" (name-of 130) (subs huge 0 65000)
                            (str (name-of 256) "a") "after" (name-of 384) "last"))]
    (try
      (d/commit! h (mapv (fn [[k v]] [:put k v]) initial))
      (d/checkpoint! h)
      (d/commit! h [[:put "" "first"] [:put "a" ""] [:delete (name-of 63)]
                    [:put (name-of 130) (subs huge 0 65000)]
                    [:put (str (name-of 256) "a") "after"]
                    [:delete (name-of 383)] [:put (name-of 384) "last"]])
      (d/checkpoint! h)
      (assert (= (mapv vec expected) (d/range h nil nil)))
      (assert (= (count expected) (:entries (d/verify-ranges! h))))
      (let [merged (page-data h)]
        (d/compact-ranges! h)
        (assert (= merged (page-data h))))
      (finally (d/close h) (ec.io.files/rm-rf dir)))))
