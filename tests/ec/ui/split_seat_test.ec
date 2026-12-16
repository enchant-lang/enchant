;; ui.internal.split.seat and a running host — one participant's half: predictions,
;; refusals, rebases, the offline queue, and seats that stay in step.
;;
;;   ec test tests/ec/ui/split_seat_test.ec
(ns test.ec.ui.split-seat-test
  (:require [clojure.test :refer [deftest is testing run-ns-report]]
            [ui.split :as split]
            [ui.internal.split.seat :as seat]
            [ui.internal.split.authority :as authority]))

(ec.sys/add-load-path "examples/split")
(require '[shopping])

(def app shopping/shopping)

(defn hello [w tab]
  (assoc (authority/current app w) :digest (:digest app) :tab tab))

(defn names [s] (mapv :name (:items (seat/shown app s))))

(defn answer
  "The authority's answer to the one proposal among `fx`, in world `w`:
   `[w' result]`."
  [w fx]
  (let [[w2 r _ _] (authority/propose app w (first (seat/proposals fx)))] [w2 r]))

(deftest a-seat-opens-only-on-its-own-contract
  (let [w (authority/initial app)]
    (is (= 0 (:revision (:sync (seat/open app (hello w "tab1"))))))
    (is (= :contract-mismatch
           (try (seat/open app (assoc (hello w "tab1") :digest "other")) (catch e (:reason (ex-data e))))))
    (is (= :bad-snapshot
           (try (seat/open app (assoc (hello w "tab1") :board {:items "no"})) (catch e (:reason (ex-data e))))))))

(deftest an-edit-shows-at-once-and-is-confirmed
  (let [w0 (authority/initial app)
        s0 (seat/open app (hello w0 "tab1"))
        [s1 fx1] (seat/step app s0 [:event [:draft "Eggs"]])
        [s2 fx2] (seat/step app s1 [:event [:add]])]
    (testing "typing stays in the seat"
      (is (= [] fx1))
      (is (= "Eggs" (:draft (:local s1)))))
    (testing "the prediction is shown before any answer, and the draft is cleared"
      (is (= "Eggs" (last (names s2))))
      (is (= 4 (count (:items (:board s2)))))
      (is (= "" (:draft (:local s2))))
      (is (= [:sent] (mapv :state (:pending (:sync s2))))))
    (testing "one proposal goes out, with a nonce that names this seat and request"
      (let [p (first (seat/proposals fx2))]
        (is (= [:add {:name "Eggs"} 0 "tab1:1"] [(:op p) (:args p) (:revision p) (:nonce p)]))))
    (let [[_ r] (answer w0 fx2)
          [s3 fx3] (seat/step app s2 [:result r])]
      (testing "the answer confirms it: nothing pending, the authority's board"
        (is (= [] fx3))
        (is (seat/settled? s3))
        (is (= 1 (:revision (:sync s3))))
        (is (= 5 (:id (last (:items (:board s3))))))
        (is (nil? (:note (:sync s3)))))
      (testing "the trace says what happened"
        (is (= [:local :proposed :confirmed] (mapv :step (:trace s3))))))))

(deftest a-control-may-name-its-intent
  (let [w0 (authority/initial app)
        [s1 fx] (seat/step app (seat/open app (hello w0 "tab1")) [:event [:intent :tick {:id 1 :got true}]])]
    (is (= :tick (:op (first (seat/proposals fx)))))
    (is (= true (:got (first (:items (seat/shown app s1))))))))

(deftest a-refusal-here-never-leaves-the-seat
  (let [s0 (seat/open app (hello (authority/initial app) "tab1"))
        [s1 fx1] (seat/step app s0 [:event [:intent :tick {:id 2 :got true}]])
        [s2 fx2] (seat/step app s0 [:event [:intent :tick {:id 1 :got "yes"}]])
        [s3 fx3] (seat/step app s0 [:event [:intent :fly {}]])]
    (is (= [[] [] []] [fx1 fx2 fx3]))
    (is (= {:where :client :reason :already-so} (:note (:sync s1))))
    (is (= :malformed-args (:reason (:note (:sync s2)))))
    (is (string? (:detail (:note (:sync s2)))))
    (is (= :unknown-intent (:reason (:note (:sync s3)))))
    (is (= "Not done: someone already did that." (split/note-text (:sync s1) shopping/reasons)))))

(deftest the-authority-refuses-and-the-seat-steps-back
  (let [w0 (authority/initial app)
        ;; another seat ticks item 1 first; this seat has not heard yet
        [w1 _ _ _] (authority/propose app w0 {:request 1 :revision 0 :digest (:digest app) :nonce "other:1"
                                              :actor nil :op :tick :args {:id 1 :got true}})
        s0 (seat/open app (hello w0 "tab1"))
        [s1 fx1] (seat/step app s0 [:event [:intent :tick {:id 1 :got true}]])
        [_ stale] (answer w1 fx1)
        [s2 fx2] (seat/step app s1 [:result stale])]
    (testing "a stale answer carries the newer board; the head is checked again on it"
      (is (= :stale-revision (:reason stale)))
      (is (= 1 (:revision (:sync s2)))))
    (testing "the newer board no longer allows it: dropped here, with the reason"
      (is (= [] fx2))
      (is (seat/settled? s2))
      (is (= {:where :client :reason :already-so} (:note (:sync s2))))
      (is (= [:proposed :rebased :rebase-refused] (mapv :step (:trace s2)))))))

(deftest a-lost-race-is-rebased-and-sent-again
  (let [w0 (authority/initial app)
        [w1 _ _ _] (authority/propose app w0 {:request 1 :revision 0 :digest (:digest app) :nonce "other:1"
                                              :actor nil :op :tick :args {:id 3 :got true}})
        s0 (seat/open app (hello w0 "tab1"))
        [s1 fx1] (seat/step app s0 [:event [:intent :tick {:id 1 :got true}]])
        [_ stale] (answer w1 fx1)
        [s2 fx2] (seat/step app s1 [:result stale])
        p (first (seat/proposals fx2))
        [_ ok] (answer w1 fx2)
        [s3 _] (seat/step app s2 [:result ok])]
    (testing "the same intent goes out again, against the newer revision, under the same nonce"
      (is (= [:tick 1 "tab1:1"] [(:op p) (:revision p) (:nonce p)])))
    (testing "and commits on top of the other seat's change"
      (is (= 2 (:revision (:sync s3))))
      (is (= [true true] (mapv :got (filter #(contains? #{1 3} (:id %)) (:items (:board s3)))))))))

(deftest the-queue-survives-a-dropped-link
  (let [w0 (authority/initial app)
        s0 (seat/open app (hello w0 "tab1"))
        [s1 fx1] (seat/step app s0 [:event [:intent :tick {:id 1 :got true}]])
        [s2 _] (seat/step app s1 [:unreachable (:request (first (seat/proposals fx1)))])
        [s3 fx3] (seat/step app s2 [:event [:intent :tick {:id 3 :got true}]])]
    (testing "no answer: the link is down, the intent waits, nothing is assumed"
      (is (= :down (:link (:sync s2))))
      (is (= [:queued] (mapv :state (:pending (:sync s2)))))
      (is (= "Offline · 1 change waiting" (split/sync-text (:sync s2)))))
    (testing "new edits keep showing and queuing while offline"
      (is (= [] fx3))
      (is (= 2 (count (:pending (:sync s3)))))
      (is (= [true true] (mapv :got (filter #(contains? #{1 3} (:id %)) (:items (seat/shown app s3)))))))
    (testing "back online, the queue goes out in order, each on the board before it"
      (let [[s4 fx4] (seat/step app s3 [:online])
            p1 (first (seat/proposals fx4))
            [w1 r1] (answer w0 fx4)
            [s5 fx5] (seat/step app s4 [:result r1])
            p2 (first (seat/proposals fx5))
            [_ r2] (answer w1 fx5)
            [s6 _] (seat/step app s5 [:result r2])]
        (is (= ["tab1:1" "tab1:2"] [(:nonce p1) (:nonce p2)]))
        (is (= [0 1] [(:revision p1) (:revision p2)]))
        (is (seat/settled? s6))
        (is (= 2 (:revision (:sync s6))))
        (is (= "All changes saved" (split/sync-text (:sync s6))))))))

(deftest the-authority-may-decide-differently-than-predicted
  (let [w0 (authority/initial app)
        s0 (seat/open app (hello w0 "tab1"))
        [s1 _] (seat/step app s0 [:event [:draft "Bananas"]])
        [s2 fx] (seat/step app s1 [:event [:add]])
        [_ r] (answer w0 fx)
        [s3 _] (seat/step app s2 [:result r])]
    (testing "the seat predicted a new row"
      (is (= 5 (count (:items (seat/shown app s2))))))
    (testing "the authority raised the quantity instead; its board wins, and the seat says so"
      (is (= 4 (count (:items (:board s3)))))
      (is (= 7 (:qty (nth (:items (:board s3)) 2))))
      (is (= :adjusted (:where (:note (:sync s3)))))
      (is (some #(= :diverged (:step %)) (:trace s3))))))

(deftest the-past-is-read-only
  (let [w0 (authority/initial app)
        s0 (seat/open app (hello w0 "tab1"))
        past {:items [{:id 1 :name "Long ago" :qty 1 :got false}]}
        [s1 _] (seat/step app s0 [:asof {:revision 0 :board past}])
        [s2 fx] (seat/step app s1 [:event [:intent :tick {:id 1 :got true}]])
        [s3 _] (seat/step app s2 [:asof nil])]
    (is (= ["Long ago"] (names s1)))
    (is (= 0 (:asof (seat/view-sync s1))))
    (is (= [] fx))
    (is (= :viewing-history (:reason (:note (:sync s2)))))
    (is (= 4 (count (names s3))))))

(deftest a-snapshot-is-adopted-only-when-newer-and-well-typed
  (let [w0 (authority/initial app)
        s0 (seat/open app (hello w0 "tab1"))
        b1 {:items [{:id 1 :name "Only" :qty 1 :got false}]}
        [s1 _] (seat/step app s0 [:snapshot {:revision 2 :board b1}])
        [s2 _] (seat/step app s1 [:snapshot {:revision 1 :board {:items []}}])
        [s3 _] (seat/step app s1 [:snapshot {:revision 3 :board {:items [{:id "x"}]}}])]
    (is (= [2 ["Only"]] [(:revision (:sync s1)) (names s1)]))
    (is (= s1 s2))
    (is (= s1 s3))))

;; ── a running host ───────────────────────────────────────────────────────────

(deftest seats-at-one-host-stay-in-step
  (let [a (split/seat app)
        b (split/seat! (:host a))]
    (try
      (split/act! a [:intent :tick {:id 1 :got true}] [:draft "Eggs"] [:add])
      (testing "the acting seat is confirmed"
        (is (= 2 (:revision (:sync @(:state-atom (:seat a))))))
        (is (= [:proposed :confirmed :local :proposed :confirmed] (mapv :step (split/trace a)))))
      (testing "the other seat hears of it without asking"
        (ec.system.process/sleep 50)
        (is (= 2 (:revision (:sync @(:state-atom b)))))
        (is (= "Eggs" (:name (last (:items (:board @(:state-atom b))))))))
      (testing "an intent the other seat already made is refused here, in words"
        (split/act! b [:intent :tick {:id 3 :got true}])
        (ec.system.process/sleep 50)
        (let [st (split/act! a [:intent :tick {:id 3 :got true}])]
          (is (= {:where :client :reason :already-so} (:note (:sync st))))
          (is (= 3 (:revision (:sync st))))))
      (testing "a seat that leaves is no longer told"
        ((:leave! b))
        (split/act! a [:intent :clear {}])
        (ec.system.process/sleep 50)
        (is (= 3 (:revision (:sync @(:state-atom b))))))
      (finally (split/stop! (:host a))))))

(deftest a-seat-is-a-ui-application
  (let [host (split/start! app)
        s (split/seat! host)]
    (try
      (is (= "shopping" (:title s)))
      (is (vector? ((:view s) @(:state-atom s))))
      (is (fn? (:on-event s)))
      (finally (split/stop! host)))))

(deftest nothing-is-acknowledged-that-is-not-on-disk
  (let [logged (atom [])
        good (authority/start app {:commit! (fn [c] (swap! logged conj (:revision (:entry c))))})
        broken (authority/start app {:commit! (fn [_] (throw (ex-info "disk full" {})))})
        p {:request 1 :revision 0 :digest (:digest app) :nonce "t:1" :actor nil :op :tick :args {:id 1 :got true}}]
    (testing "a commit reaches the log before its answer"
      (let [r (authority/ask good :intent p)]
        (is (= [true 1] [(:ok r) (:revision r)]))
        (is (= [1] @logged))))
    (testing "a log that refuses: no answer is ever sent, and the authority is gone"
      (is (= :down (authority/ask broken :intent p)))
      (is (= :down (authority/ask broken :current))))
    (testing "a refusal commits nothing and logs nothing"
      (is (= :stale-revision (:reason (authority/ask good :intent (assoc p :nonce "t:2")))))
      (is (= [1] @logged)))
    (testing "a running authority explains a proposal without deciding it"
      (is (= :stale-revision (:reason (authority/ask good :why (assoc p :nonce "t:3")))))
      (is (= 1 (:revision (authority/ask good :current)))))
    (authority/ask good :stop)))

(deftest a-replayed-log-must-replay
  (let [ok {:request 1 :revision 0 :digest (:digest app) :nonce "t:1" :actor nil :op :tick :args {:id 1 :got true}}
        pid (authority/start app {:replay [ok]})]
    (testing "a good log is decided before anything is served"
      (is (= 1 (:revision (authority/ask pid :current)))))
    (testing "a log line the authority refuses fails the start, naming the reason"
      (is (= :stale-revision
             (:reason (try (authority/start app {:replay [ok (assoc ok :nonce "t:2" :revision 5 :op :remove :args {:id 1})]})
                           (catch e (ex-data e)))))))
    (authority/ask pid :stop)))

(deftest an-old-answer-never-answers-a-new-question
  (let [pid (authority/start app)
        slow (ec.system.process/make-ref)]
    ;; a stale answer to an earlier call, still in this mailbox
    (ec.system.process/send (ec.system.process/self) [:split/current slow {:revision 999}])
    (is (= 0 (:revision (authority/ask pid :current))))
    (is (= 999 (receive [:split/current r v] :when (= r slow) (:revision v) (after 100 :none))))
    (authority/ask pid :stop)))

(let [r (run-ns-report "test.ec.ui.split-seat-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (doseq [f (:failed r)] (println "FAILED" (pr-str f)))
  (assert (= 0 (count (:failed r))))
  (assert (< 0 (count (:passed r)))))
