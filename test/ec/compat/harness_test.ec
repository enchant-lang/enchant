(ns ec.compat.harness-test
  (:require [clojure.test :refer [deftest is are testing run-ns-report]]
            [clojure.instant :as instant]
            [cljs.test :as cljs-t]
            [clojure.core-test.portability :as p]
            [sci.core :as sci]))

;; Verify Enchant-native Clojure compatibility primitives:
;; reader conditionals (#? / #?@), symbolic floats (##Inf / ##-Inf / ##NaN),
;; var/resolve/eval/in-ns, assoc/drop/nth guards, hierarchies, and clojure.test.

(deftest reader-conditionals-and-symbolic-floats
  (is (= :ec #?(:ec :ec :cljs :js :default :def)))
  (is (= :def #?(:cljs :js :default :def)))
  (is (= [1 2 3 4] [1 #?@(:ec [2 3] :default [9]) 4]))
  (is (= [1 4] [1 #?@(:cljs [2 3]) 4]))
  (is (> ##Inf 1e300))
  (is (< ##-Inf -1e300))
  (is (float? ##NaN))
  (is (NaN? ##NaN))
  (is (not (= ##NaN ##NaN)))
  (is (not (< ##NaN 0)))
  (is (not (> ##NaN 0)))
  (is (not (<= ##NaN 0)))
  (is (not (>= ##NaN 0)))
  (is (not (= 1 1.0)))
  (is (== 1 1.0 1N 1M 2/2))
  (is (= 5/6 (+ 1/2 1/3)))
  (is (= 1 (* 2/3 3/2)))
  (is (ratio? 3/4))
  (is (not (ratio? 4/2)))
  (is (= 3 (numerator 3/4)))
  (is (= 4 (denominator 3/4))))

(deftest eval-resolve-and-var-primitives
  (is (= 7 (eval '(+ 3 4))))
  (is (some? (resolve 'assoc)))
  (is (nil? (resolve 'definitely-not-a-real-symbol-xyz)))
  (is (= 6 (#'+ 1 2 3)))
  (is (= 42 (sci/eval-string "(+ 40 2)"))))

(deftest assoc-drop-nth-safety-guards
  (is (= {:a 1 :b 2} (assoc {:a 1} :b 2)))
  (is (= [10 20 30] (assoc [10 20] 2 30)))
  (is (thrown? Exception (assoc [] -1 0)))
  (is (thrown? Exception (assoc [1 2] 5 0)))
  (is (thrown? Exception (assoc {:a 1} :odd)))
  (is (thrown? Exception (assoc 42 :a 1)))
  (is (= [3 4] (into [] (drop 2) [1 2 3 4])))
  (is (thrown? Exception (nth [1 2] 5)))
  (is (= :nf (nth [1 2] 5 :nf)))
  (is (thrown? Exception (reset! (atom 1)))))

(deftest hierarchies-and-predicates
  (let [h (-> (make-hierarchy)
              (derive ::rect ::shape)
              (derive ::square ::rect))]
    (is (isa? h ::square ::rect))
    (is (isa? h ::square ::shape))
    (is (not (isa? h ::rect ::square)))
    (is (= #{::rect} (parents h ::square)))
    (is (= #{::rect ::shape} (ancestors h ::square)))
    (is (= #{::square ::rect} (descendants h ::shape)))
    (is (not (isa? (underive h ::square ::rect) ::square ::shape))))
  (is (p/lazy-seq? (iterate inc 0)))
  (is (p/big-int? 123456789012345678901234567890N))
  (is (uuid? (uuid "00000000-0000-0000-0000-000000000000")))
  (is (= 1.5M (bigdec "1.5"))))

(deftest table-driven-are-and-thrown-with-msg
  (are [x y] (= x y)
       3 (+ 1 2)
       6 (* 2 3)
       [1 2] (conj [1] 2))
  (is (thrown-with-msg? Exception #"out of bounds" (assoc [1] 5 0)))
  (is (p/thrown? (assoc 42 :k :v))))

(deftest metadata-preservation-and-reader-meta
  (let [xm {:a 1 :b -7}
        m (with-meta {:foo 1 :bar 2} xm)
        v (with-meta [1 2 3] xm)
        s (with-meta #{1 2 3} xm)]
    ;; Equality & hash transparency
    (is (= m {:foo 1 :bar 2}))
    (is (= v [1 2 3]))
    (is (= s #{1 2 3}))
    (is (= xm (meta m)))
    (is (= xm (meta v)))
    (is (= xm (meta s)))
    ;; Preservation across persistent operations
    (is (= xm (meta (assoc m :baz 3))))
    (is (= xm (meta (dissoc m :foo))))
    (is (= xm (meta (select-keys m [:bar]))))
    (is (= xm (meta (merge m {:baz 3}))))
    (is (= xm (meta (merge-with + m {:foo 9}))))
    (is (= xm (meta (into m {:baz 3}))))
    (is (= xm (meta (empty m))))
    (is (= xm (meta (conj v 4))))
    (is (= xm (meta (assoc v 1 99))))
    (is (= xm (meta (pop v))))
    (is (= xm (meta (replace {2 20} v))))
    (is (= xm (meta (into v [4 5]))))
    (is (= xm (meta (empty v))))
    (is (= xm (meta (conj s 4))))
    (is (= xm (meta (disj s 2))))
    (is (= xm (meta (into s [4 5]))))
    (is (= xm (meta (empty s))))
    ;; vary-meta and reader metadata
    (is (= {:a 1 :b -7 :c 3} (meta (vary-meta m assoc :c 3))))
    (is (= {:foo true} (meta ^:foo [1 2])))
    (is (= {:a true :b true} (meta ^:a ^:b [1 2])))
    (is (= {:sum 3} (meta ^{:sum (+ 1 2)} {:x 1})))
    (is (= {:tag 'String} (meta '^String foo)))
    ;; Non-IMeta types throw
    (is (thrown? Exception (with-meta nil {:a 1})))
    (is (thrown? Exception (with-meta 42 {:a 1})))
    (is (thrown? Exception (with-meta :kw {:a 1})))
    (is (thrown? Exception (with-meta "str" {:a 1})))))

(deftest sorted-collections-and-subseq
  (let [sm (sorted-map :c 3 :a 1 :b 2)
        sm-desc (sorted-map-by > 1 :one 3 :three 2 :two)
        ss (sorted-set 3 1 4 1 5 9 2)
        ss-desc (sorted-set-by (comparator >) 1 5 3 2 4)]
    (is (sorted? sm))
    (is (sorted-map? sm))
    (is (not (sorted-set? sm)))
    (is (= [:a :b :c] (vec (keys sm))))
    (is (= [1 2 3] (vec (vals sm))))
    (is (= {:a 1 :b 2 :c 3} sm))
    (is (= [[:c 3] [:b 2] [:a 1]] (vec (rseq sm))))
    (is (= [[:b 2] [:c 3]] (vec (subseq sm >= :b))))
    (is (= [[:b 2]] (vec (subseq sm > :a < :c))))
    (is (= [[:b 2] [:a 1]] (vec (rsubseq sm <= :b))))
    (is (= [3 2 1] (vec (keys sm-desc))))
    (is (= [3 2 1 0] (vec (keys (assoc sm-desc 0 :zero)))))
    (is (sorted-map? (empty sm-desc)))
    (is (= [2 1] (vec (keys (assoc (empty sm-desc) 1 :a 2 :b)))))
    (is (sorted? ss))
    (is (sorted-set? ss))
    (is (= [1 2 3 4 5 9] (vec ss)))
    (is (= #{1 2 3 4 5 9} ss))
    (is (= [9 5 4 3 2 1] (vec (rseq ss))))
    (is (= [3 4 5] (vec (subseq ss >= 3 <= 5))))
    (is (= [5 4 3] (vec (rsubseq ss >= 3 <= 5))))
    (is (= [5 4 3 2 1] (vec ss-desc)))
    (is (sorted-set? (disj ss-desc 3)))
    (is (= [5 4 2 1] (vec (disj ss-desc 3))))
    (is (= [10 1] (vec (conj (empty ss-desc) 1 10))))))

(deftest instant-tagged-literals-and-ns-maps
  ;; #inst RFC-3339 parsing & validation
  (let [d0 #inst "1970-01-01T00:00:00Z"
        d1 #inst "2020-01-01T00:00:00Z"
        d2 #inst "2020-01-01T02:00:00+02:00"
        d3 #inst "2020-01-01T00:00:00.123Z"
        d4 #inst "1969-12-31T23:59:59Z"
        d5 #inst "2000-02-29T12:00:00Z"]
    (is (inst? d0))
    (is (= 0 (inst-ms d0)))
    (is (= 1577836800000 (inst-ms d1)))
    (is (= (inst-ms d1) (inst-ms d2)))
    (is (= (+ 1577836800000 123) (inst-ms d3)))
    (is (= -1000 (inst-ms d4)))
    (is (= (inst-ms d1) (inst-ms (instant/read-instant-date "2020-01-01"))))
    (is (inst? d5)))
  ;; Invalid calendar dates throw
  (is (thrown? Exception (instant/read-instant-date "2019-02-29")))
  (is (thrown? Exception (instant/read-instant-date "2020-13-01")))
  (is (thrown? Exception (instant/read-instant-date "2020-04-31")))
  (is (thrown? Exception (instant/read-instant-date "not-a-date")))
  ;; #uuid, tagged-literal, namespaced maps #:ns{...}
  (let [u #uuid "f81d4fae-7dec-11d0-a765-00a0c91e6bf6"
        tl (tagged-literal 'foo [1 2])]
    (is (uuid? u))
    (is (= "f81d4fae-7dec-11d0-a765-00a0c91e6bf6" (.toString u)))
    (is (tagged-literal? tl))
    (is (= 'foo (:tag tl)))
    (is (= [1 2] (:form tl))))
  (is (= {:user/a 1 :b 2 :other/c 3} #:user{:a 1 :_/b 2 :other/c 3}))
  (is (thrown? Exception (read-string "#no.such/tag [1 2]"))))

(deftest option-a-hybrid-laziness-and-for
  ;; Infinite streams compose lazily without forcing
  (let [evens (filter even? (map #(* % 3) (range)))
        big (take 5 (drop 1000 (range 100000000)))
        cat-inf (take 7 (lazy-cat [1 2] (range)))]
    (is (not (realized? evens)))
    (is (= [0 6 12 18 24] (vec (take 5 evens))))
    (is (= [1000 1001 1002 1003 1004] (vec big)))
    (is (= [1 2 0 1 2 3 4] (vec cat-inf)))
    ;; Streaming structural equality short-circuits on infinite seqs
    (is (not (= (range) (cons 99 (range)))))
    (is (= (take 4 (range)) [0 1 2 3]))
    ;; Lazy `for` with :let / :when / :while modifiers over huge ranges
    (is (= [0 4 16 36]
           (vec (for [x (range 100000000)
                      :let [sq (* x x)]
                      :while (< sq 50)
                      :when (even? x)]
                  sq))))
    ;; `doseq` with :let / :when / :while
    (let [acc (atom [])]
      (doseq [x (range)
              :while (< x 6)
              :when (odd? x)
              :let [y (* x 10)]]
        (swap! acc conj y))
      (is (= [10 30 50] @acc)))
    ;; Streaming `some`, `every?`, `zipmap`, `cycle`, `interleave`, `interpose`
    (is (= 10 (some #(when (>= % 10) %) (range))))
    (is (false? (every? #(< % 5) (range))))
    (is (= {:a 0 :b 1 :c 2} (zipmap [:a :b :c] (range))))
    (is (= [:a :b :a :b :a] (vec (take 5 (cycle [:a :b])))))
    (is (= [0 :s 1 :s 2] (vec (take 5 (interpose :s (range))))))))

(deftest complete-transducers-and-eduction
  ;; Stateless & stateful transducers
  (is (= [1 2 3 4] (into [] cat [[1 2] [] [3 4]])))
  (is (= [1 2 3] (into [] (distinct) [1 2 1 3 2])))
  (is (= [1 2 1 3] (into [] (dedupe) [1 1 2 2 2 1 3 3])))
  (is (= [[1 2] [3 4] [5]] (into [] (partition-all 2) [1 2 3 4 5])))
  (is (= [[1 1] [2] [3 3 3]] (into [] (partition-by identity) [1 1 2 3 3 3])))
  (is (= [0 :x 1 :x 2] (into [] (interpose :x) [0 1 2])))
  (is (= [[0 :a] [1 :b]] (into [] (map-indexed vector) [:a :b])))
  (is (= [[1 :b]] (into [] (keep-indexed #(when (odd? %1) [%1 %2])) [:a :b :c])))
  (is (= [:A 1 :b 2] (into [] (replace {:a :A}) [:a 1 :b 2])))
  (is (= [0 2 4] (into [] (take-nth 2) (range 6))))
  (is (= [1 2] (into [] (take-while #(< % 3)) [1 2 3 4])))
  (is (= [3 4] (into [] (drop-while #(< % 3)) [1 2 3 4])))
  (is (= :stop (into [] (halt-when #{:stop}) [1 2 :stop 3])))
  (is (= {:hit :stop :seen [1 2]}
         (into [] (halt-when #{:stop} (fn [r v] {:hit v :seen r})) [1 2 :stop 3])))
  ;; `completing`, `eduction`, `sequence` (single & multi-coll), `run!` short-circuit
  (let [c (atom 0)
        rf (completing conj #(do (swap! c inc) (vec %)))
        ed (eduction (map inc) (filter even?) (range 6))]
    (is (= [2 4 6] ed))
    (is (= ["2" "4" "6"] (transduce (map str) rf [] ed)))
    (is (= 1 @c)))
  (is (= [11 12 13] (vec (sequence (map +) [1 2 3] (repeat 10)))))
  (is (nil? (run! reduced (range)))))

(deftest volatiles-and-tap-system
  ;; Pure-Enchant volatiles
  (let [v (volatile! 10)]
    (is (volatile? v))
    (is (not (atom? v)))
    (is (= 10 @v))
    (is (= 20 (vreset! v 20)))
    (is (= 25 (vswap! v + 5)))
    (is (= 25 @v)))
  ;; Pure-Enchant tap> / add-tap / remove-tap / tap->
  (let [seen (atom [])
        f (fn [x] (swap! seen conj x))]
    (add-tap f)
    (is (true? (tap> :hello)))
    (is (= 42 (tap-> 42)))
    (remove-tap f)
    (tap> :ignored)
    (is (= [:hello 42] @seen))))

(let [r (run-ns-report "ec.compat.harness-test")]
  (println (str "__EC_TEST_DETAIL__\t"
                (count (:passed r)) " deftests, "
                (:assertions r) " asserts"))
  (assert (= 0 (count (:failed r))))
  (assert (= 11 (count (:passed r)))))

:ok
