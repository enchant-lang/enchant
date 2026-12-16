(ns ec.compat.harness-test
  (:require [clojure.test :refer [deftest is are testing run-ns-report]]
            [clojure.instant :as instant]
            [clojure.zip :as zip]
            [clojure.data :as data]
            [clojure.edn :as edn]
            [clojure.pprint :as pprint]
            [clojure.stacktrace :as stacktrace]
            [clojure.inspector :as inspector]
            [clojure.core.reducers :as r]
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
  ;; Eager indexed walks must not allocate a realm-owned letfn table.
  (let [before (ec.atom/live-count)]
    (dotimes [_ 100]
      (map-indexed vector [:x nil false])
      (keep-indexed vector [:x nil false]))
    (is (= before (ec.atom/live-count))))
  (is (= [[0 :x] [1 nil] [2 false]] (vec (map-indexed vector [:x nil false]))))
  (is (= [0 2] (vec (keep-indexed (fn [i x] (when x i)) [true nil true]))))
  (is (= [[0 10] [1 11]] (vec (take 2 (map-indexed vector (iterate inc 10))))))
  (is (= [10 12] (vec (take 2 (keep-indexed (fn [i x] (when (even? i) x)) (iterate inc 10))))))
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

(deftest pure-enchant-clojure-zip
  (let [z (zip/vector-zip [[1 2] [3 [4 5]] 6])]
    (is (zip/branch? z))
    (is (= [1 2] (zip/node (zip/down z))))
    (is (= 1 (zip/node (-> z zip/down zip/down))))
    (is (= 2 (zip/node (-> z zip/down zip/down zip/right))))
    (is (= [1] (vec (zip/lefts (-> z zip/down zip/down zip/right)))))
    (is (= [[1 99 2] [3 [4 5]] 6]
           (-> z zip/down zip/down (zip/insert-right 99) zip/root)))
    (is (= [[10 2] [3 [4 5]] 6]
           (-> z zip/down zip/down (zip/edit * 10) zip/root)))
    (is (= [[0 1 2 3] [3 [4 5]] 6]
           (-> z zip/down (zip/insert-child 0) (zip/append-child 3) zip/root)))
    (is (= [[2] [3 [4 5]] 6]
           (-> z zip/down zip/down zip/remove zip/root)))
    ;; Depth-first walk collecting leaves
    (let [leaves (loop [loc z acc []]
                   (if (zip/end? loc)
                     acc
                     (recur (zip/next loc)
                            (if (zip/branch? loc) acc (conj acc (zip/node loc))))))]
      (is (= [1 2 3 4 5 6] leaves)))))

(deftest pure-enchant-data-and-reducers
  ;; clojure.data/diff
  (is (= [{:a 1} {:a 2 :c 3} {:b 4}]
         (data/diff {:a 1 :b 4} {:a 2 :b 4 :c 3})))
  (is (= [#{1} #{3} #{2}] (data/diff #{1 2} #{2 3})))
  (is (= [nil [nil 2] [1]] (data/diff [1] [1 2])))
  ;; clojure.core.reducers
  (is (= [2 4 6] (into [] (r/filter even? (r/map inc (range 6))))))
  (is (= [1 2 3 4 5] (into [] (r/flatten [1 [2 [3 4]] 5]))))
  (is (= [10 20 30] (r/foldcat (r/map #(* % 10) [1 2 3]))))
  (is (= 15 (r/fold + (r/map inc [0 1 2 3 4]))))
  (is (= 6 (r/reduce + (r/take 3 [1 2 3 4 5])))))

(deftest pure-enchant-edn-pprint-stacktrace-inspector
  ;; clojure.edn with :readers, :default, :eof
  (is (= :my-eof (edn/read-string {:eof :my-eof} "   ")))
  (is (= {:x 42} (edn/read-string {:readers {'double #(* 2 %)}} "{:x #double 21}")))
  (is (= ['custom/tag [1 2]]
         (edn/read-string {:default (fn [t f] [t f])} "#custom/tag [1 2]")))
  (is (= "{:a 1, :b [2 3]}" (edn/write-string {:b [2 3] :a 1})))
  ;; clojure.pprint
  (is (= "[1 2 3]" (pprint/write [1 2 3] :stream nil)))
  (is (= "hello 42!" (pprint/cl-format nil "hello ~d!" 42)))
  ;; clojure.stacktrace
  (is (= {:message "root"}
         (stacktrace/root-cause {:message "outer" :cause {:message "root"}})))
  ;; clojure.inspector
  (is (true? (inspector/atom? 42)))
  (is (false? (inspector/atom? [1 2])))
  (is (= 2 (inspector/get-child-count {:a 1 :b 2})))
  (is (= 2 (:row-count (inspector/inspect-table [{:a 1} {:a 2}])))))

(def ^:dynamic *test-dyn* :root)
(defn- read-test-dyn [] *test-dyn*)

(defprotocol PDescribable
  (describe [this]))

(defrecord Point2D [x y]
  PDescribable
  (describe [_] (str "Point(" x "," y ")")))

(deftype BoxedVal [v]
  PDescribable
  (describe [_] (str "Box(" v ")")))

(deftest protocols-defrecord-deftype-reify
  (let [p (->Point2D 3 4)
        b (->BoxedVal 99)
        r (reify PDescribable
            (describe [_] "Reified!"))]
    (is (record? p))
    (is (not (record? b)))
    (is (not (map? b)))
    (is (= {:x 3 :y 4} (into {} p)))
    (is (not (= p {:x 3 :y 4})))
    (is (= p (map->Point2D {:x 3 :y 4})))
    (is (instance? Point2D p))
    (is (instance? BoxedVal b))
    (is (extends? PDescribable Point2D))
    (is (extends? PDescribable BoxedVal))
    (is (satisfies? PDescribable p))
    (is (satisfies? PDescribable b))
    (is (satisfies? PDescribable r))
    (is (= "Point(3,4)" (describe p)))
    (is (= "Box(99)" (describe b)))
    (is (= "Reified!" (describe r)))
    ;; Runtime `extend` on built-in type
    (extend String PDescribable {:describe (fn [s] (str "Str:" s))})
    (is (= "Str:hi" (describe "hi")))))

(deftest full-multimethods-and-preferences
  (let [h (-> (make-hierarchy)
              (derive :rect :shape)
              (derive :square :rect))]
    (defmulti area (fn [x y] [x y]) :hierarchy h)
    (defmethod area [:rect :shape] [_ _] :rect-shape)
    (defmethod area [:shape :rect] [_ _] :shape-rect)
    (defmethod area :default [_ _] :other)
    (is (thrown? Exception (area :rect :rect)))
    (prefer-method area [:rect :shape] [:shape :rect])
    (is (= :rect-shape (area :rect :rect)))
    (is (= {[:rect :shape] #{[:shape :rect]}} (prefers area)))
    (is (= #{[:rect :shape] [:shape :rect] :default} (set (keys (methods area)))))
    (is (fn? (get-method area [:rect :shape])))
    (remove-method area [:rect :shape])
    (is (= :shape-rect (area :rect :rect)))
    (remove-all-methods area)
    (is (= {} (methods area)))))

(deftest dynamic-binding-with-redefs-and-delays
  ;; Dynamic binding + nested with-redefs
  (is (= :root (read-test-dyn)))
  (binding [*test-dyn* :bound]
    (is (= :bound (read-test-dyn)))
    (with-redefs [*test-dyn* :redef]
      (is (= :bound (read-test-dyn)))))
  (is (= :root (read-test-dyn)))
  ;; with-local-vars + while
  (is (= 120
         (with-local-vars [acc 1 cnt 5]
           (while (> @cnt 0)
             (var-set acc (* @acc @cnt))
             (var-set cnt (dec @cnt)))
           @acc)))
  ;; delay, force, realized?, exception identity caching
  (let [calls (atom 0)
        d (delay (swap! calls inc) :done)
        bad (delay (throw (Exception. "boom")))]
    (is (delay? d))
    (is (not (atom? d)))
    (is (not (realized? d)))
    (is (= :done @d))
    (is (= :done (force d)))
    (is (realized? d))
    (is (= 1 @calls))
    (let [e1 (try @bad (catch e e))
          e2 (try @bad (catch e e))]
      (is (identical? e1 e2))))
  ;; promise & deliver
  (let [p (promise)]
    (is (not (realized? p)))
    (is (= :timeout (deref p 1 :timeout)))
    (deliver p 42)
    (deliver p 99)
    (is (realized? p))
    (is (= 42 @p))))

(deftest clojure-11-and-13-destructuring-and-selector
  ;; Clojure 1.11 trailing map kwargs destructuring
  (let [add (fn [n & {:keys [a b]}] (+ n a b))]
    (is (= 13 (add 10 :a 1 :b 2)))
    (is (= 13 (add 10 {:a 1 :b 2})))
    (is (= 107 ((partial add 100 :a 1) {:a 5 :b 2}))))
  ;; Clojure 1.13 :keys! / :syms! / :strs! / & / :req! / :missing / :select / :excess / :all / :or
  (let [m {:a 1 :b 2 :extra 99 :nested {:x 10 :y 20}}
        {:keys! [a & :b]
         :keys [z]
         :req! {{:keys! [x]} :nested}
         :or {z 42}
         :select sel
         :excess exc
         :all all-m} m]
    (is (= [1 42 10] [a z x]))
    (is (= {:a 1 :b 2 :z 42 :nested {:x 10}} sel))
    (is (= {:extra 99 :nested {:y 20}} exc))
    (is (= all-m (merge-deep sel exc)))
    (is (thrown? Exception (let [{:keys! [a b]} {:a 1}] a)))
    (is (= {:b nil} (let [{:keys! [a b] :missing miss} {:a 1}] miss))))
  ;; Clojure 1.13 selector macro + req! + assoc-some + merge-deep + auto-resolved ::kw
  (let [s (selector {:keys! [a] :keys [z] :or {z 7} :select _ :missing _ :excess _})]
    (is (= {:select {:a 1 :z 7} :excess {:b 2}} (s {:a 1 :b 2})))
    (is (= {:select {:z 7} :missing {:a nil}} (s {}))))
  (is (= 1 (req! {:a 1} :a)))
  (is (thrown? Exception (req! {} :a)))
  (is (= {:a 1} (assoc-some {:a 1} :b nil)))
  (is (= {:a {:x 1 :y 2}} (merge-deep {:a {:x 1}} {:a {:y 2}})))
  (is (= :ec.compat.harness-test/local-kw ::local-kw))
  (is (= {:ec.compat.harness-test/a 1} #::{:a 1})))

(defprotocol Wave2MetaProto :extend-via-metadata true
  (w2-meta-op [this] [this x]))

(defrecord Wave2MultiRec [base]
  Wave2MetaProto
  (w2-meta-op [_] base)
  (w2-meta-op [_ x] (+ base x)))

(deftest wave2-atoms-control-printer-transients-queues-precision-protocols
  ;; swap-vals! & reset-vals!
  (let [a (atom 10)]
    (is (= [10 15] (swap-vals! a + 5)))
    (is (= [15 :done] (reset-vals! a :done)))
    (is (= :done @a)))
  ;; condp & multi-constant case & as->
  (is (= :two (condp = 2 1 :one 2 :two :other)))
  (is (= 6 (condp + 2 4 :>> identity)))
  (is (thrown? IllegalArgumentException (condp = 99 1 :one)))
  (is (= :group (case 2 (1 2 3) :group :other)))
  (is (thrown? IllegalArgumentException (case 99 1 :one)))
  (is (= 9 (as-> 2 x (+ x 1) (* x 3))))
  ;; every-pred, some-fn, fnil 4-arg, max-key/min-key tie-breaks-last, update-vals/keys meta
  (is (true? ((every-pred number? even?) 2 4 6)))
  (is (false? ((every-pred number? odd?) 1 :a)))
  (is (true? ((some-fn number? odd?) :a 1)))
  (is (= [:a :b :c 4] ((fnil vector :a :b :c) nil nil nil 4)))
  (is (= {:x 1 :second true} (max-key :x {:x 1} {:x 1 :second true})))
  (is (= {:x 1 :second true} (min-key :x {:x 1} {:x 1 :second true})))
  (is (= {:m 1} (meta (update-vals (with-meta {:a 1} {:m 1}) inc))))
  (is (= {:m 1} (meta (update-keys (with-meta {:a 1} {:m 1}) name))))
  ;; re-matcher / re-find 1-arg / re-groups / nth matcher
  (let [m (re-matcher #"(\d+)-(\d+)" "12-34 56-78")]
    (is (= ["12-34" "12" "34"] (re-find m)))
    (is (= ["12-34" "12" "34"] (re-groups m)))
    (is (= "34" (nth m 2)))
    (is (= :nf (nth m 9 :nf)))
    (is (= ["56-78" "56" "78"] (re-find m))))
  ;; Throwable->map & ex-info 3-arg & nil data
  (is (= {} (ex-data (ex-info "m" nil))))
  (is (nil? (ex-data (RuntimeException. "plain"))))
  (let [tm (Throwable->map (Exception. "outer" (ex-info "inner" {:k 1})))]
    (is (= "inner" (:cause tm)))
    (is (= {:k 1} (:data tm)))
    (is (= ["outer" "inner"] (mapv :message (:via tm)))))
  ;; Printer controls & with-out-str (surviving VM tier-up!)
  (dotimes [_ 8]
    (is (= "(0 1 ...)" (binding [*print-length* 2] (print-str (range 5)))))
    (is (= "(0 (1 #))" (binding [*print-level* 2] (print-str '(0 (1 (2)))))))
    (is (= "#:u{:a 1}" (binding [*print-namespace-maps* true] (pr-str {:u/a 1}))))
    (is (= "hi\n" (with-out-str (println "hi")))))
  ;; Vector rendering preserves the recursive printer and its controls.
  (is (= "[]" (pr-str [])))
  (is (= "[\"x\" [1 \"λ\"] nil true]" (pr-str ["x" [1 "λ"] nil true])))
  (is (= "[x [1 λ] nil true]" (print-str ["x" [1 "λ"] nil true])))
  (is (= "[1 #]" (binding [*print-level* 1] (pr-str [1 [2 3]]))))
  (is (= "[1 ...]" (binding [*print-length* 1] (pr-str [1 2 3]))))
  (is (= "[...]" (binding [*print-length* 0] (pr-str [1]))))
  (is (= "[^{:seen true} [1]]" (binding [*print-meta* true] (pr-str [(with-meta [1] {:seen true})]))))
  (let [values (vec (range 4096))]
    (is (= values (edn/read-string (pr-str values)))))
  ;; Real transients + post-persistent! guard + empty?
  (let [t (conj! (transient [1 2]) 3)
        _ (is (false? (empty? t)))
        _ (is (true? (empty? (transient []))))
        p (persistent! t)]
    (is (= [1 2 3] p))
    (is (thrown? Exception (conj! t 4))))
  ;; PersistentQueue
  (let [q (into clojure.lang.PersistentQueue/EMPTY [10 20 30])]
    (is (not (vector? q)))
    (is (= 10 (peek q)))
    (is (= [20 30] (pop q)))
    (is (= (hash [10 20 30]) (hash q))))
  ;; with-precision rounding modes
  (is (= 4.55556M (with-precision 6 :rounding HALF_UP (+ 3.5555555M 1))))
  (is (= 4.55555M (with-precision 6 :rounding FLOOR (+ 3.5555555M 1))))
  (is (= 4.5555M (with-precision 6 :rounding UNNECESSARY (+ 3.5555M 1))))
  ;; Multi-arity defrecord + :extend-via-metadata true
  (let [r (->Wave2MultiRec 10)
        m (with-meta {} {`w2-meta-op (fn ([_] :m0) ([_ x] [:m1 x]))})]
    (is (= [10 15] [(w2-meta-op r) (w2-meta-op r 5)]))
    (is (= [:m0 [:m1 7]] [(w2-meta-op m) (w2-meta-op m 7)]))))

(let [r (run-ns-report "ec.compat.harness-test")]
  (println (str "__EC_TEST_DETAIL__\t"
                (count (:passed r)) " deftests, "
                (:assertions r) " asserts"))
  (assert (= 0 (count (:failed r))))
  (assert (= 19 (count (:passed r)))))

:ok
