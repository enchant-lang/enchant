;; ui.split — the declaration, the wire, the authority's decisions and the
;; REPL tools, without a process or a socket.
;;
;;   ec test tests/ec/ui/split_test.ec
(ns test.ec.ui.split-test
  (:require [clojure.test :refer [deftest is testing run-ns-report]]
            [ui.split :as split]
            [ui.internal.split.protocol :as wire]
            [ui.internal.split.authority :as authority]))

(ec.sys/add-load-path "examples/split")
(ec.sys/add-load-path "research/js-actors/apps")
(ec.sys/add-load-path "research/js-actors")
(require '[shopping])

(def app shopping/shopping)

;; ── the wire ─────────────────────────────────────────────────────────────────

(def types {:item [:record {:id [:int 0 9] :name [:text 1 3] :kids [:list 2 :item]}]
            :kind [:one-of :a :b]})

(deftest the-wire-is-closed
  (testing "a value of the declared type"
    (is (wire/ok? types :item {:id 1 :name "ab" :kids [{:id 2 :name "x" :kids []}]}))
    (is (wire/ok? types :kind :a))
    (is (wire/ok? types :exact 9007199254740993000)))
  (testing "anything else is not, and a broken contract fails closed"
    (is (not (wire/ok? types :item {:id 1 :name "ab"})))
    (is (not (wire/ok? types :item {:id 1 :name "ab" :kids [] :extra 1})))
    (is (not (wire/ok? types :kind :c)))
    (is (not (wire/ok? types :nope 1)))
    (is (not (wire/ok? types [:tuple 1] 1)))
    (is (not (wire/ok? types :bool 1))))
  (testing "text is measured in codepoints"
    (is (= 1 (wire/text-length "🍌")))
    (is (wire/ok? {} [:text 1 1] "🍌"))
    (is (not (wire/ok? {} [:text 1 1] "ab"))))
  (testing "nesting is bounded"
    (let [node (fn node [d] {:id 1 :name "x" :kids (if (zero? d) [] [(node (dec d))])})]
      (is (wire/ok? types :item (node 5)))
      (is (not (wire/ok? types :item (node 30)))))))

(deftest explain-names-the-first-offending-part
  (is (nil? (wire/explain types :item {:id 1 :name "ab" :kids []})))
  (let [p (wire/explain types :item {:id 1 :name "ab" :kids [{:id 2 :name "abcd" :kids []}]})]
    (is (= [:kids 0 :name] (:path p)))
    (is (= :text-too-long (:problem p)))
    (is (= "at [:kids 0 :name]: text may have at most 3 characters" (wire/problem-text p))))
  (is (= :missing-key (:problem (wire/explain types :item {:id 1 :name "ab"}))))
  (is (= [:extra] (:path (wire/explain types :item {:id 1 :name "ab" :kids [] :extra 1}))))
  (is (= :out-of-range (:problem (wire/explain types [:int 0 5] 9)))))

(deftest projection-keeps-only-what-is-declared
  (is (= {:id 1 :name "ab" :kids [{:id 2 :name "x" :kids []}]}
         (wire/project types :item {:id 1 :name "ab" :secret 9 :kids [{:id 2 :name "x" :kids [] :z 1}]}))))

;; ── the declaration ──────────────────────────────────────────────────────────

(deftest the-contract-is-the-one-the-browser-build-hashed
  ;; The research showcases were compiled to JavaScript once, each with the
  ;; digest of its contract. The same declarations must still hash to them.
  (doseq [[stem var-name] [["showcase" "launch-board"] ["outline" "outline"] ["groceries" "groceries"]
                           ["team" "team-board"] ["triage" "triage"] ["ledger" "ledger"]]]
    (testing stem
      (let [js (get (ec.data.json/decode (ec.io.files/read (str "research/js-actors/out/" stem ".contract.json"))) "digest")
            a (do (ec.sys/ensure-loaded stem) (ec.ns/fetch stem var-name))]
        (is (= js (:digest a)))))))

(defn- declare-app [decl fns] (try (split/app "t" decl fns) :declared (catch e (:problems (ex-data e)))))

(def tiny-decl
  '{:wire {:board [:record {:n [:int 0 99]}]}
    :server {:init init :snapshot :board}
    :intents {:bump {:params {:by [:int 1 9]} :apply bump}}})

(def tiny-fns
  {:server {:init (fn [] {:n 0 :hidden "x"}) :snapshot :board}
   :intents {:bump {:params {:by [:int 1 9]} :apply (fn [s a] (update s :n + (:by a)))}}})

(deftest a-declaration-that-cannot-work-is-refused-with-hints
  (is (= :declared (declare-app tiny-decl tiny-fns)))
  (testing "a misspelt key is named, with the one that was meant"
    (let [ps (declare-app (assoc-in tiny-decl [:intents :bump :chekc] 'f) tiny-fns)]
      (is (= [[:intents :bump :chekc]] (mapv :path ps)))
      (is (= "did you mean :check?" (:hint (first ps))))))
  (testing "a wire type that names nothing"
    (let [ps (declare-app (assoc-in tiny-decl [:server :snapshot] :bord) tiny-fns)]
      (is (= [:server :snapshot] (:path (first ps))))
      (is (= "did you mean :board?" (:hint (first ps))))))
  (testing "a malformed type, a missing :apply, a role that is not a function"
    (is (= [[:wire :board :n]] (mapv :path (declare-app (assoc-in tiny-decl [:wire :board] [:record {:n [:int 9 0]}]) tiny-fns))))
    (is (= [[:intents :bump :apply]]
           (mapv :path (declare-app tiny-decl (update-in tiny-fns [:intents :bump] dissoc :apply)))))
    (is (= [[:intents :bump :check]]
           (mapv :path (declare-app (assoc-in tiny-decl [:intents :bump :check] 'c)
                                    (assoc-in tiny-fns [:intents :bump :check] :not-a-fn))))))
  (testing "an intent named like a built-in, when the app keeps history"
    (let [decl (-> tiny-decl (assoc-in [:server :history] 5) (assoc-in [:intents :undo] {:params {} :apply 'f}))
          fns (assoc-in tiny-fns [:intents :undo] {:params {} :apply (fn [s _] s)})]
      (is (= [[:intents :undo]] (mapv :path (declare-app decl fns)))))))

(deftest describe-and-doctor-read-an-app
  (let [d (split/describe app)]
    (is (= "shopping" (:name d)))
    (is (= :basket (:board d)))
    (is (= [:add :change :clear :remove :tick] (mapv :op (:intents d))))
    (is (= {:id [:int 1 9999] :got :bool} (:params (first (filter #(= :tick (:op %)) (:intents d)))))))
  (is (= [] (split/doctor app)))
  (is (contains? (split/apps) "shopping"))
  (testing "advice for an app that works but could be better; an error for one whose :init gives no board"
    (let [bare (split/app "bare" tiny-decl tiny-fns)]
      (is (= #{:advice} (set (map :level (split/doctor bare)))))
      (is (some #(= [:intents :bump :predict] (:path %)) (split/doctor bare))))
    (let [broken (split/app "broken" tiny-decl (assoc-in tiny-fns [:server :init] (fn [] {:n 500})))]
      (is (= [:server :init] (:path (first (filter #(= :error (:level %)) (split/doctor broken)))))))))

;; ── the authority's decisions ────────────────────────────────────────────────

(defn prop [req rev nonce op args]
  {:request req :revision rev :digest (:digest app) :nonce nonce :actor nil :op op :args args})

(deftest the-authority-decides
  (let [w0 (authority/initial app)
        [w1 r1 s1 c1] (authority/propose app w0 (prop 1 0 "t:1" :tick {:id 1 :got true}))
        [w2 r2 _ _] (authority/propose app w1 (prop 2 1 "t:2" :add {:name "Eggs"}))
        [_ r3 _ _] (authority/propose app w2 (prop 3 1 "t:3" :remove {:id 1}))
        [_ r4 _ _] (authority/propose app w2 (prop 4 2 "t:4" :remove {:id 99}))
        [_ r5 s5 c5] (authority/propose app w2 (prop 5 2 "t:2" :add {:name "Eggs"}))
        [_ r6 _ _] (authority/propose app w2 (assoc (prop 6 2 "t:6" :clear {}) :digest "nope"))
        [_ r7 _ _] (authority/propose app w2 (prop 7 2 "t:7" :tick {:id 1 :got "yes"}))
        [_ r8 _ _] (authority/propose app w2 (prop 8 2 "t:8" :fly {}))
        [_ r9 _ _] (authority/propose app w2 {:op :tick})]
    (testing "a commit advances the revision, publishes, and hands the log a commit"
      (is (= [true 1] [(:ok r1) (:revision r1)]))
      (is (= 1 (:revision s1)))
      (is (= {:id 1 :got true} (:args c1))))
    (testing "an add commits and the board grows"
      (is (= [true 2 5] [(:ok r2) (:revision r2) (count (:items (:board r2)))])))
    (testing "what the board does not declare never leaves the authority"
      (is (= [:items] (keys (:board r2))))
      (is (= 6 (:next-id (:state w2)))))
    (testing "every refusal is named, and nothing is published or logged"
      (is (= :stale-revision (:reason r3)))
      (is (= :no-such-item (:reason r4)))
      (is (= :client-outdated (:reason r6)))
      (is (= :unknown-intent (:reason r8))))
    (testing "malformed arguments say what is wrong with them"
      (is (= :malformed-args (:reason r7)))
      (is (= "at [:got]: expected true or false, got \"yes\"" (:detail r7))))
    (testing "what is not a proposal is refused before any gate"
      (is (= :malformed-proposal (:reason r9)))
      (is (string? (:detail r9))))
    (testing "a repeated nonce is answered once more, committing nothing"
      (is (= [true true 2] [(:ok r5) (:duplicate r5) (:revision r5)]))
      (is (nil? s5))
      (is (nil? c5)))))

(deftest play-decides-a-script
  (let [r (split/play app [[:add {:name "Eggs"}] [:add {:name "Eggs"}] [:tick {:id 1 :got true}]
                           [:tick {:id 1 :got true}] [:change {:id 1 :delta 5}]])]
    (is (= [true true true false false] (mapv :ok (:steps r))))
    (is (= [:already-so :malformed-args] (mapv :reason (drop 3 (:steps r)))))
    (is (= 3 (:revision r)))
    (testing "the authority merged the second Eggs instead of adding a row"
      (is (= 2 (:qty (last (:items (:board r)))))))
    (testing "the world it answers continues the play"
      (is (= 4 (:revision (split/play app [[:clear {}]] {:world (:world r)})))))))

(deftest why-walks-the-gates
  (let [w (split/why app :tick {:id 99 :got true})]
    (is (= [false :no-such-item] [(:ok w) (:reason w)]))
    (is (= [:digest :signed-in :declared :args :revision :check] (mapv :gate (:steps w))))
    (is (= [true true true true true false] (mapv :passed (:steps w)))))
  (is (= true (:ok (split/why app :tick {:id 1 :got true}))))
  (is (= :stale-revision (:reason (split/why app :tick {:id 1 :got true} {:revision 7}))))
  (is (= (mapv first authority/gates) (mapv :gate (:steps (split/why app :tick {:id 1 :got true}))))))

;; ── people and history ───────────────────────────────────────────────────────

(defn team-init [] {:cards [] :next 1})
(defn team-add [s args who] (assoc s :cards (conj (:cards s) {:id (:next s) :text (:text args) :by (:id who)})
                                     :next (inc (:next s))))
(defn team-people [] [{:id "ana" :name "Ana" :role :lead :secret "x"} {:id "dev" :name "Dev" :role :viewer}])
(defn team-allow [who _ _] (when (= :viewer (:role who)) :viewers-only-watch))
(defn team-says [_ args] (str "added " (:text args)))
(defn team-undo-allow [who _] (when (not= :lead (:role who)) :only-the-lead-undoes))

(split/defapp team
  {:wire {:card [:record {:id [:int 1 999] :text [:text 1 40] :by [:text 1 32]}]
          :board [:record {:cards [:list 50 :card]}]}
   :server {:init team-init :snapshot :board :people team-people :history 3 :undo-allow team-undo-allow}
   :intents {:add {:params {:text [:text 1 40]} :apply team-add :allow team-allow :says team-says}}})

(deftest people-and-history
  (let [r (split/play team [[:add {:text "one"}]
                            [:add {:text "two"} {:as "ana"}]
                            [:add {:text "three"} {:as "dev"}]
                            [:add {:text "four"} {:as "nobody"}]
                            [:undo {} {:as "dev"}]
                            [:undo {} {:as "ana"}]
                            [:redo {} {:as "ana"}]
                            [:redo {} {:as "ana"}]])
        steps (:steps r)]
    (testing "an app with a roster requires a person on it, and asks whether they may"
      (is (= [:not-signed-in nil :viewers-only-watch :not-signed-in] (mapv :reason (take 4 steps)))))
    (testing ":apply of three arguments receives the person; :says words the feed"
      (is (= "ana" (:by (first (:cards (:board r))))))
      (is (= "added two" (:says (nth steps 1)))))
    (testing "undo and redo are intents like any other: shared, permitted, recorded"
      (is (= [:only-the-lead-undoes nil nil :nothing-to-redo] (mapv :reason (drop 4 steps))))
      (is (= ["undid added two" "redid added two"] (mapv :says (take 2 (drop 5 steps)))))
      (is (= 1 (count (:cards (:board r)))))
      (is (= 3 (:revision r))))
    (testing "the roster's private fields stay private"
      (is (= [{:id "ana" :name "Ana" :role :lead} {:id "dev" :name "Dev" :role :viewer}]
             (authority/public-people team))))
    (testing "the feed and the next undo are part of what a newcomer is told"
      (let [c (authority/current team (:world r))]
        (is (= [1 2 3] (mapv :revision (:recent c))))
        (is (= "added two" (:says (:undo (:history c)))))
        (is (nil? (:redo (:history c))))))))

(let [r (run-ns-report "test.ec.ui.split-test")]
  (println (str "__EC_TEST_DETAIL__\t" (count (:passed r)) " deftests, " (:assertions r) " asserts"))
  (doseq [f (:failed r)] (println "FAILED" (pr-str f)))
  (assert (= 0 (count (:failed r))))
  (assert (< 0 (count (:passed r)))))
