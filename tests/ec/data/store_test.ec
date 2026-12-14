;; tests/ec/data/store_test.ec — the Enchant key/value store and its B-tree.
(ns ec.data.store-test)

(defn- fresh-dir [tag] (str (ec.sys/tmp-dir) "/ec-store-" tag "-" (ec.sys/pid) "-" (ec.sys/unique-id)))

;; ── ec.data.sorted against a reference sorted-map ──────────────────────────
(let [ref (atom (sorted-map))
      t (atom ec.data.sorted/empty-tree)]
  (dotimes [i 3000]
    (let [k (str "k" (mod (* i 7919) 1500))]
      (if (= 0 (mod i 5))
        (do (swap! t ec.data.sorted/del k) (swap! ref dissoc k))
        (do (swap! t ec.data.sorted/put k i) (swap! ref assoc k i)))))
  (let [got (volatile! [])]
    (ec.data.sorted/visit @t nil nil false (fn [k v] (vswap! got conj [k v]) true))
    (assert (= @got (mapv vec @ref)) "sorted: forward walk matches reference"))
  (let [got (volatile! [])]
    (ec.data.sorted/visit @t ["k1" false] ["k5" true] true (fn [k _] (vswap! got conj k) true))
    (assert (= @got (vec (reverse (filter (fn [k] (and (pos? (compare k "k1")) (<= (compare k "k5") 0)))
                                          (keys @ref)))))
            "sorted: bounded reverse walk matches reference"))
  (assert (every? (fn [e] (= (val e) (ec.data.sorted/lookup @t (key e)))) @ref) "sorted: lookups")
  (assert (nil? (ec.data.sorted/lookup @t "absent")) "sorted: absent key"))

;; ── WAL, checkpoint, reopen ────────────────────────────────────────────────
(let [dir (fresh-dir "life")
      h (ec.data.store/open dir)]
  (ec.data.store/put! h "b" "2")
  (ec.data.store/put! h "a" "1")
  (ec.data.store/put! h "c" "3" true)
  (ec.data.store/delete! h "b")
  (assert (= "1" (ec.data.store/get h "a")))
  (assert (nil? (ec.data.store/get h "b")) "delete shadows")
  (assert (= :dflt (ec.data.store/get h "zz" :dflt)))
  (assert (= 3 (ec.data.store/commit! h [[:put "d" "4"] [:delete "a"] [:put "e" "5"]])))
  (assert (= [["c" "3"] ["d" "4"] ["e" "5"]] (ec.data.store/range h nil nil)))
  (assert (nil? (ec.data.store/commit! h [[:put "x" "1"]] true ["c" "nope"])) "guard refuses")
  (assert (= 1 (ec.data.store/commit! h [[:put "x" "1"]] true ["c" "3"])) "guard admits")
  (assert (ec.data.store/cas! h "c" "3" "33"))
  (assert (not (ec.data.store/cas! h "c" "3" "x")))
  (assert (ec.data.store/cas! h "new" nil "n") "cas from absent")
  (ec.data.store/checkpoint! h)
  (dotimes [i 300] (ec.data.store/put! h (str "k" (+ 1000 i)) (str "v" i)))
  (ec.data.store/checkpoint! h)
  (ec.data.store/put! h "k1100" "over")
  (ec.data.store/delete! h "k1101")
  (assert (= 299 (ec.data.store/count-range h "k" "l")) "hi-exclusive count")
  (assert (= {:count 5 :capped true} (ec.data.store/count-keys h "k1000" "k1004" 5)) "exact limit capped")
  (assert (= {:count 5 :capped false} (ec.data.store/count-keys h "k1000" "k1004" 6)))
  (assert (= ["k1102" "k1100" "k1099" "k1098"]
             (mapv (fn [e] (ec.data.bytes/to-string (first e)))
                   (:entries (ec.data.store/scan h {:lo ["k1098" true] :hi ["k1103" false] :reverse? true}))))
          "reverse merge of delta over snapshot")
  (let [p (ec.data.store/page h "k1" nil nil 3 false 6)]
    (assert (and (empty? (:entries p)) (:byte-limited? p)) "strict budget refuses the first row"))
  (assert (= 1 (count (:entries (ec.data.store/range-page h "k1" nil nil 3 false 6)))) "range-page admits the first row")
  (let [err (try (ec.data.store/open dir) nil (catch e e))]
    (assert (= :store-already-open (:reason (ex-data err))) "typed writer-lock error"))
  (ec.data.store/close h)
  (assert (not (ec.data.store/alive? h)))
  (let [h2 (ec.data.store/open dir)]
    (assert (= "over" (ec.data.store/get h2 "k1100")) "WAL replays over snapshot")
    (assert (nil? (ec.data.store/get h2 "k1101")))
    (assert (= "v102" (ec.data.store/get h2 "k1102")))
    (assert (= 304 (:keys (ec.data.store/stats h2))))
    (ec.data.store/close h2))
  (ec.io.files/rm-rf dir))

;; ── torn WAL tail ──────────────────────────────────────────────────────────
(let [dir (fresh-dir "torn")
      h (ec.data.store/open dir)]
  (ec.data.store/put! h "a" "1" true)
  (ec.data.store/put! h "b" "2" true)
  (ec.data.store/close h)
  (ec.io.files/append (str dir "/ec.wal") "ECWL\u0001garbage")
  (let [h2 (ec.data.store/open dir)]
    (assert (= ["1" "2"] [(ec.data.store/get h2 "a") (ec.data.store/get h2 "b")]) "intact records survive")
    (ec.data.store/put! h2 "c" "3" true)
    (ec.data.store/close h2))
  (let [h3 (ec.data.store/open dir)]
    (assert (= "3" (ec.data.store/get h3 "c")) "torn tail truncated before new appends")
    (ec.data.store/close h3))
  (ec.io.files/rm-rf dir))

(println "ec.data.store: ok")
