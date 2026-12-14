(ns datom.ballot-test
  (:require [datom :as d] [datom.store :as store] [datom.store-durable :as disk]
            [ec.runtime.cluster :as wire] [datom.replica.ballot :as b] [ec.dev.check.verify.model :as model]))

(def root (store/fresh-path ".ballot"))
(def names ["a" "b" "c"])
(def group (b/group "test" names))
(def pairs [[0 1] [0 2] [1 2]])
(def first-choice {:group (:id group) :revision 1 :owner "east"})
(def rival (assoc first-choice :owner "west"))
(def next-choice (assoc rival :revision 2))
(defn open [name] (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) b/schema))
(defn attempt [f] (try (f) (catch e (:kind (ex-data e)))))
(defn wrapped [peer wrap] (assoc peer :call (fn [request] (wrap (:call peer) request))))
(defn subset [peers pair] (mapv #(nth peers %) pair))
(defn lose-reply [peer]
  (wrapped peer (fn [send request]
                  (let [response (send request)]
                    (when-not (= :accept (:op request)) response)))))
(defn stream [i j] (str "desk-" i "-" j))

(try
  (let [stores (mapv open names) peers (mapv b/local stores names)]
    (try
      (doseq [i (range 3)] (b/enroll! (nth stores i) group (nth names i)))
      (assert (= :invalid-membership
                 (attempt #(b/directory (assoc group :members ["a" "c" "d"]) [(first peers)]))))
      (assert (= :wrong-voter (attempt #(b/enroll! (first stores) group "c"))))
      (assert (= :invalid-membership (attempt #(b/directory group [(first peers) (first peers)]))))
      (assert (= :invalid-membership
                 (attempt #(b/directory group [(first peers) (b/local (first stores) "b")]))))
      (assert (= :no-quorum (attempt #(b/latest! (b/directory group [(first peers)]) "desk" nil))))
      (doseq [i (range 3) j (range 3)]
        (let [votes (subset peers (nth pairs i))
              lost (b/directory group (mapv lose-reply votes))]
          (assert (= :no-quorum (attempt #(b/decide! lost (stream i j) nil first-choice))))))
      (finally (doseq [s stores] (d/close! s)))))
  ;; No prepare or accept replay can rely on volatile voter state.
  (let [stores (mapv open names) peers (mapv b/local stores names)
        via (fn [pair] (b/directory group (subset peers pair)))
        cases (vec (for [i (range 3) j (range 3)] [i j]))
        check! (fn [[i j]]
                 (let [old (via (nth pairs i)) replacement (via (nth pairs j))
                       key (stream i j)]
                   (assert (= :route-changed (attempt #(b/decide! replacement key nil rival))))
                   (assert (= first-choice (b/latest! replacement key nil)))
                   (assert (= next-choice (b/decide! replacement key first-choice next-choice)))
                   (assert (= next-choice (b/latest! old key first-choice)))
                   (assert (= :directory-regressed (attempt #(b/latest! old key rival))))
                   true))]
    (try
      (let [proof (model/forall (model/gen-elements cases) check! {})]
        (assert (= :proven-bounded (:modality proof)))
        (assert (= 9 (:tried proof))))
      ;; Delay the first proposer's second accept. An intersecting pair
      ;; can help the first value or choose a rival if no vote was seen.
      (doseq [[key pair expected] [["seen" [0 2] first-choice] ["hidden" [1 2] rival]]]
        (let [winner (via pair)
              delayed (wrapped (second peers)
                        (fn [send request]
                          (when (= :accept (:op request))
                            (attempt #(b/decide! winner key nil rival)))
                          (send request)))
              original (b/directory group [(first peers) delayed])]
          (attempt #(b/decide! original key nil first-choice))
          (assert (= next-choice (b/decide! winner key expected next-choice)))
          ;; A stale minority may still hold a conflicting first vote.
          ;; Once revision two is chosen, do not run prepare or accept
          ;; for revision one, even when a read sees that minority.
          (doseq [p pairs]
            (let [ops (atom [])
                  counted (mapv #(wrapped % (fn [send req]
                                             (when (= 1 (:revision req))
                                               (swap! ops conj (:op req)))
                                             (send req))) (subset peers p))
                  directory (b/directory group counted)]
              (assert (= {:head next-choice :entries [expected next-choice]}
                         (b/history! directory key 0 2)))
              (assert (= [:inspect :inspect] @ops))))
          (doseq [p pairs] (assert (= next-choice (b/latest! (via p) key nil))))))
      ;; A mixed pair can advance only as far as both replies cover.
      ;; Exercise the actual wire codec, including oversized pairs.
      (let [exercise
            (fn [key payload n]
              (let [dir (via [0 1])
                    values (mapv #(assoc first-choice :revision (inc %) :data payload) (range n))
                    run (fn [legacy]
                          (let [calls (atom [])
                                observe (fn [peer]
                                          (wrapped peer
                                            (fn [send req]
                                              (let [reply (send req)
                                                    frame (wire/encode-wire
                                                            (if (= legacy (:name peer))
                                                              (dissoc reply :tail) reply))]
                                                (assert (<= (ec.data.bytes/size frame) 16384))
                                                (when (= :inspect (:op req))
                                                  (swap! calls conj (:revision req)))
                                                (wire/decode-wire frame)))))
                                d (b/directory group (mapv observe (take 2 peers)))]
                            (assert (= {:head (peek values) :entries values}
                                       (b/history! d key 0 64)))
                            @calls))]
                (reduce #(b/decide! dir key %1 %2) nil values)
                (assert (= [] (:entries (b/history! dir key n 1))))
                (assert (= (subvec values 0 2) (:entries (b/history! dir key 0 2))))
                (assert (= (* 2 (dec n)) (count (run "a"))))
                (let [calls (run nil)]
                  ;; Changing pairs can re-ballot the head. Count the stable reads first.
                  (assert (= values (:entries (b/history! (via [2 1]) key 0 64))))
                  calls)))]
        (assert (= [1 1 9 9] (exercise "pages" "small" 11)))
        (assert (= [1 1 2 2] (exercise "large" (apply str (repeat 6600 "x")) 3)))
        (let [send (:call (first peers))
              req {:group (:id group) :voter "a" :stream "pages" :op :inspect :revision 1}]
          (assert (= :invalid-ballot (attempt #(send (assoc req :through 9)))))
          (assert (= :invalid-ballot (attempt #(send (assoc req :through 0)))))
          (assert (= :invalid-ballot (attempt #(send (assoc req :op :prepare :number 2 :through 2)))))))
      ;; Fresh decisions need no preflight inspection. A builder that
      ;; declines to propose does not leave a promise on the next slot.
      (let [ops (atom [])
            observed (mapv #(wrapped % (fn [send req]
                                         (swap! ops conj (:op req))
                                         (send req))) peers)
            dir (b/directory group observed)]
        (assert (= [nil first-choice]
                   (b/advance! dir "quick" (fn [prior] (assert (nil? prior)) first-choice))))
        (assert (= [:head :head :prepare :prepare :accept :accept] @ops))
        (reset! ops [])
        (assert (= [first-choice nil] (b/advance! dir "quick" (fn [_] nil))))
        (assert (= [:head :head] @ops))
        (assert (= :route-changed (attempt #(b/advance! dir "gap" (fn [_] next-choice)))))
        (assert (= nil (b/latest! dir "gap" nil))))
      ;; Lose both first-round promises. Recovery must move above them.
      (let [calls (atom [])
            lost (mapv #(wrapped % (fn [send req]
                                     (let [result (send req)]
                                       (swap! calls conj [(:op req) (:number req)])
                                       (when-not (and (= :prepare (:op req)) (= 1 (:number req)))
                                         result)))) (subset peers [0 1]))
            dir (b/directory group lost)]
        (assert (= first-choice (b/decide! dir "prepare-lost" nil first-choice)))
        (assert (= [[:head nil] [:head nil] [:prepare 1] [:prepare 1]
                    [:inspect nil] [:inspect nil] [:prepare 2] [:prepare 2]
                    [:accept 2] [:accept 2]] @calls))
        (assert (= first-choice (b/latest! (via [1 2]) "prepare-lost" nil))))
      ;; A promise made by one coordinator cannot be reused by another.
      (let [call (:call (first peers))
            request {:group (:id group) :voter "a" :stream "one" :revision 1 :number 5 :op :prepare}
            accept (assoc request :op :accept :value first-choice)]
        (assert (:state (call request)))
        (assert (nil? (:state (call request))))
        (assert (:state (call accept)))
        (assert (:state (call accept)))
        (assert (nil? (:state (call (assoc accept :value rival)))))
        (assert (nil? (:state (call (assoc accept :number 4))))))
      (let [calls (atom 0)
            slow (wrapped (last peers) (fn [_ _] (swap! calls inc) nil))
            fast (b/directory group [(first peers) (second peers) slow])]
        (assert (= first-choice (b/decide! fast "fast" nil first-choice)))
        (assert (zero? @calls))
        (let [ops (atom [])
              counted (mapv #(wrapped % (fn [send req]
                                          (swap! ops conj (:op req))
                                          (send req))) peers)
              stable (b/directory group counted)]
          (assert (= first-choice (b/latest! stable "fast" first-choice)))
          (assert (= [:head :head] @ops))
          (assert (= :directory-regressed (attempt #(b/latest! stable "fast" rival)))))
        (assert (= first-choice (b/latest! (b/directory group [slow (first peers) (second peers)]) "fast" nil)))
        (assert (pos? @calls)))
      (finally (doseq [s stores] (d/close! s)))))
  (finally (doseq [n names ext ["" ".blobs"]] (ec.io.fs/rm-rf (str root n ext)))))
