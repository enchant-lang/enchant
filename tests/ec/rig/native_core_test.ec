(ns ec.rig.native-core-test (:require [clojure.test :refer [deftest is run-ns-report]] [rig.native.core :as c]))

(defn- run-all
  "Drive a world to rest with a fake executor that makes every action succeed."
  [world event]
  (loop [r (c/step world event) log [] n 0]
    (let [acts (filterv (fn [a] (contains? #{:start :stop} (:do a))) (:do r))]
      (if (or (empty? acts) (> n 1000))
        {:world (:world r) :log log}
        (let [a (first acts)
              ev {:ev (if (= :start (:do a)) :started :stopped) :key (:key a) :gen (:gen a) :now (:now (:world r))}
              ;; the other actions of this round are already in flight; answer them too
              w (reduce (fn [w a2] (c/absorb w {:ev (if (= :start (:do a2)) :started :stopped)
                                                :key (:key a2) :gen (:gen a2) :now (:now w)}))
                        (:world r) (rest acts))]
          (recur (c/step w ev) (into log (map (fn [x] [(:do x) (:key x)]) acts)) (inc n)))))))

(def bp {:disk {:kind :value}
         :db   {:kind :proc :argv ["db"] :needs [:disk] :ports [5432] :memory 512}
         :api  {:kind :value :needs [:db] :ports [8080] :memory 100}
         :log  {:kind :value}})

(deftest boots-in-dependency-order
  (let [r (run-all {:want {} :is {} :now 0} {:ev :want :want (c/normalize bp) :now 0})]
    (is (c/settled? (:world r)))
    (is (= [[:start :disk] [:start :log] [:start :db] [:start :api]] (:log r)))))

(deftest refuses-bad-blueprints
  (is (= [] (c/problems (c/normalize bp))))
  (is (= :cycle (:problem (first (c/problems (c/normalize (assoc-in bp [:disk :needs] [:api])))))))
  (is (= :missing-need (:problem (first (c/problems (c/normalize (assoc-in bp [:log :needs] [:nope])))))))
  (is (= :port-clash (:problem (first (c/problems (c/normalize (assoc-in bp [:log :ports] [8080])))))))
  (is (= :memory-over (:problem (first (c/problems (c/normalize bp) {:memory 600}))))))

(deftest change-restarts-only-downstream
  (let [w (:world (run-all {:want {} :is {} :now 0} {:ev :want :want (c/normalize bp) :now 0}))
        bp2 (assoc-in bp [:db :argv] ["db" "--fast"])
        p (c/plan w (c/normalize bp2))
        r (run-all w {:ev :want :want (c/normalize bp2) :now 1})]
    (is (= [{:do :stop :key :api} {:do :stop :key :db} {:do :start :key :db} {:do :start :key :api}] p))
    (is (= (mapv (fn [a] [(:do a) (:key a)]) p) (:log r)))
    (is (c/settled? (:world r)))
    (is (= 1 (get-in (:world r) [:is :disk :gen])))
    (is (= 1 (get-in (:world r) [:is :log :gen])))))

(deftest crash-takes-dependents-down-then-back
  (let [w (:world (run-all {:want {} :is {} :now 0} {:ev :want :want (c/normalize bp) :now 0}))
        r1 (c/step w {:ev :exited :key :db :gen 1 :error :oom :now 100})]
    (is (= :down (get-in (:world r1) [:is :db :status])))
    (is (= [:stop :wake] (mapv :do (:do r1))))
    (is (= :api (:key (first (:do r1)))))
    (let [w2 (:world (c/step (:world r1) {:ev :stopped :key :api :gen 1 :now 101}))
          r (run-all w2 {:ev :tick :now 1000})]
      (is (= [[:start :db] [:start :api]] (:log r)))
      (is (c/settled? (:world r))))))

(deftest gives-up-after-repeated-failures
  (let [w0 {:want (c/normalize {:x {:kind :value}}) :is {} :now 0}
        final (loop [w (:world (c/step w0 {:ev :tick :now 0})) t 0 n 0]
                (if (or (= :failed (get-in w [:is :x :status])) (> n 20))
                  w
                  (let [g (get-in w [:is :x :gen])
                        w1 (:world (c/step w {:ev :start-failed :key :x :gen g :error :boom :now t}))]
                    (recur (:world (c/step w1 {:ev :tick :now (+ t 60000)})) (+ t 60000) (inc n)))))]
    (is (= :failed (get-in final [:is :x :status])))
    (is (c/settled? final))
    ;; a changed spec gets a fresh chance
    (let [r (c/step final {:ev :want :want (c/normalize {:x {:kind :value :v 2}}) :now 1})]
      (is (= [:start :wake] (mapv :do (:do r)))))))

(deftest stale-messages-are-ignored
  (let [w (:world (run-all {:want {} :is {} :now 0} {:ev :want :want (c/normalize bp) :now 0}))
        r (c/step w {:ev :exited :key :db :gen 0 :now 5})]
    (is (= [] (:do r)))
    (is (= (:is w) (:is (:world r))))))

(deftest unanswered-orders-are-asked-again-never-assumed
  (let [w0 {:want (c/normalize {:x {:kind :proc}}) :is {} :now 0}
        r1 (c/step w0 {:ev :tick :now 0})
        ;; the start is never answered: at its deadline the component is ordered to stop
        r2 (c/step (:world r1) {:ev :tick :now 5000})]
    (is (= [{:do :stop :key :x :gen 1 :force true}] (filterv (fn [a] (= :stop (:do a))) (:do r2))))
    (is (= :stopping (get-in (:world r2) [:is :x :status])))
    ;; a late answer to the start changes nothing
    (is (= :stopping (get-in (:world (c/step (:world r2) {:ev :started :key :x :gen 1 :now 5001})) [:is :x :status])))
    ;; the stop is not answered either: it is asked again
    (let [r3 (c/step (:world r2) {:ev :tick :now 10000})]
      (is (= [{:do :stop :key :x :gen 1 :force true}] (filterv (fn [a] (= :stop (:do a))) (:do r3))))
      ;; once confirmed gone it counts as a failure and is retried after a backoff
      (let [r4 (c/step (:world r3) {:ev :stopped :key :x :gen 1 :now 10001})]
        (is (= :down (get-in (:world r4) [:is :x :status])))
        (is (= 1 (get-in (:world r4) [:is :x :restarts])))
        (is (= [:wake] (mapv :do (:do r4))))))))

(deftest census-disagreement-is-settled-by-an-order
  (let [w (:world (run-all {:want {} :is {} :now 0} {:ev :want :want (c/normalize bp) :now 0}))
        same (c/step w {:ev :census :running {:disk 1 :db 1 :api 1 :log 1} :now 5})
        r (c/step w {:ev :census :running {:disk 1 :api 1 :log 1} :now 5})]
    (is (= [] (:do same)))
    ;; :db is missing from the census: stop what stands on it, and order :db itself stopped
    (is (= #{[:stop :db] [:stop :api]} (set (map (fn [a] [(:do a) (:key a)]) (filter (fn [a] (= :stop (:do a))) (:do r))))))
    (is (= :stopping (get-in (:world r) [:is :db :status])))))

(deftest removal-stops-leaves-first-and-forgets
  (let [w (:world (run-all {:want {} :is {} :now 0} {:ev :want :want (c/normalize bp) :now 0}))
        r (run-all w {:ev :want :want (c/normalize (dissoc bp :api :db)) :now 1})]
    (is (= [[:stop :api] [:stop :db]] (:log r)))
    (is (= #{:disk :log} (set (keys (:is (:world r))))))))

(let [r (run-ns-report "ec.rig.native-core-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (when (seq (:failed r)) (println (pr-str (:failed r))))
  (assert (= 0 (count (:failed r))))
  (assert (= 9 (count (:passed r)))))
