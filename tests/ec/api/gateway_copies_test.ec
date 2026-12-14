(ns api.gateway-copies-test
  (:require [datom :as d] [datom.store :as store] [datom.store.durable :as disk]
            [datom.replica.attributes :as a] [datom.replica.repair :as repair]
            [datom.replica.ballot :as b] [datom.replica.routing :as r]
            [integrations.sync.ownership :as gate] [dev.verify.model :as model]))

(def p (a/causal-plan "desk" {:owner :register}))
(def root (store/fresh-path ".copies"))
(defn open [name schema]
  (d/connect-with (disk/open (str root name) {:layout :paged-ranges}) schema))
(defn node [c id domain]
  (assoc (r/local c p id domain) :repair-source [id 1]))
(defn refused [f] (try (f) nil (catch e (:kind (ex-data e)))))
(defn put! [c id]
  (let [edit (a/prepare (d/db c) p id [[id :owner :put "Ada"]])]
    (a/accept! c p edit)
    edit))

;; The only acceptable corroboration is a second domain with a matching
;; durable snapshot from its own route. All snapshots have equal height.
(defn check-domains [x y z out]
  (let [here (node x "x" "one") db (a/snapshot! x p)
        cases (vec (for [domain ["one" "two"] reply [:good :missing :owner :fork]
                         epoch [1 2]] [domain reply epoch]))
        law (fn [[domain reply epoch]]
              (let [other (node y "y" domain)
                    read (case reply :good (:read other) :owner (:read here)
                               :missing (fn [_] nil) :fork (:read (node z "z" "two")))
                    m {:epoch 1 :nodes [here (assoc other :read read)]}
                    client (r/client out p (str "probe-" domain) (fn [] m) 2)
                    result (try (r/confirm-through! client "x" epoch db) (catch e nil))]
                (= (and (= domain "two") (= reply :good) (= epoch 1)) (some? result))))
        proof (model/forall (model/gen-elements cases) law {})]
    (assert (= :proven-bounded (:modality proof)))
    (assert (= 16 (:tried proof)))))

(let [names ["a" "b" "c"] group (b/group "desk" names)
      voters (mapv #(open % b/schema) names)
      dir (b/directory group (mapv b/local voters names))
      x (open "x" r/schema) y (open "y" r/schema) z (open "z" r/schema)
      out (open "out" r/schema)
      left (node x "x" "one") right (node y "y" "two") spare (node z "z" "three")
      pair [left right]
      members (atom {:epoch 1 :nodes pair})
      reader (fn [id n] (r/client out p id (fn [] @members) n))
      client (reader "copy" 2)
      head #(gate/current! dir "feed" p "review")
      promote (fn [prior c] (gate/assign-through! dir "feed" p "review" prior "x" x 1 c))
      resolve (gate/resolver dir "feed" p "review" "x" x client)]
  (try
    (doseq [n (range 3)] (b/enroll! (nth voters n) group (nth names n)))
    (let [first-edit (put! x "one")]
      (a/accept! y p first-edit)
      (put! z "another")
      (check-domains x y z out)
      (reset! members {:epoch 1 :nodes [left (node x "duplicate" "two")]})
      (assert (= :duplicate-store (refused #(promote nil client))))
      (reset! members {:epoch 1 :nodes [left spare]})
      (assert (= :insufficient-copies (refused #(promote nil (reader "fork" 2)))))
      (assert (= :invalid-client (refused #(promote nil (reader "weak" 1)))))
      (assert (nil? (head))))
    ;; The directory changes inside a successful snapshot callback.
    (reset! members {:epoch 1 :nodes [left (assoc right :read
                  (fn [ids] (reset! members {:epoch 2 :nodes []}) ((:read right) ids)))]})
    (assert (= :membership-changed (refused #(promote nil client))))
    (assert (nil? (head)))
    (reset! members {:epoch 1 :nodes pair})
    (assert (= :membership-regression (refused #(promote nil client))))
    (reset! members {:epoch 3 :nodes pair})
    (let [serve (repair/serve-coverage y p ["x" 1] ["y" 1])
          db (a/snapshot! x p) cut (a/head db p)
          key (repair/coverage-endpoint p ["x" 1] ["y" 1])
          answer (serve [key 1 (:prefix cut) 1 512])
          replay (fn [_] answer)
          other-cut (a/head (a/snapshot! z p) p)]
      (assert (repair/confirmed? p ["x" 1] ["y" 1] cut serve))
      (assert (not (repair/confirmed? p ["x" 1] ["y" 1] other-cut replay)))
      (assert (not (repair/confirmed? p ["x" 1] ["y" 2] cut replay)))
      (assert (not (repair/confirmed? p ["x" 2] ["y" 1] cut replay)))
      (assert (= :invalid-member (refused #(repair/coverage-endpoint p ["x" 1] ["x" 2]))))
      (assert (= :bad-request (refused #(serve [key 1 (:prefix cut) 2 512]))))
      (assert (= :unverified-cut (refused #(serve [key 1 (:prefix other-cut) 1 512]))))
      (reset! members {:epoch 3 :nodes [left right (assoc spare :repair-source ["y" 2])]})
      (assert (= :duplicate-source (refused #(promote nil (reader "alias" 2)))))
      (reset! members {:epoch 3 :nodes pair}))
    (let [s (promote nil client) token (resolve)]
      (assert (= :gateway.v3 (:kind s)))
      (assert (= :copies-required (refused (gate/resolver dir "feed" p "review" "x" x))))
      (assert (= :copies-required (refused #(promote s nil))))
      (assert (= :copies-required
                 (refused (gate/standby dir "feed" p "review" s "y" y 1 nil (fn [] :unreachable) 1))))
      (let [second-edit (put! x "two")]
        (assert (= :insufficient-copies (refused resolve)))
        (assert (= s (head)))
        (a/accept! y p second-edit)
        (assert (= token (resolve)))
        (assert (= 2 (:revision (head)))))
      ;; A new client cannot silently remap a pinned directory epoch.
      (reset! members {:epoch 3 :nodes (conj pair spare)})
      (assert (= :membership-regression (refused #(promote (head) (reader "new" 2)))))
      (reset! members {:epoch 4 :nodes (conj pair spare)})
      (assert (= :insufficient-copies (refused #(promote (head) (reader "three" 3)))))
      (let [fetch (repair/serve x p "x" 1)]
        (repair/round! z p (fn [_ _] fetch) "x" 1 8 32768))
      (let [strong (promote (head) (reader "three" 3))]
        (assert (= 3 (get-in strong [:placement :copies])))
        (assert (= :copies-required (refused resolve)))
        (assert (= :copies-required (refused #(promote strong client))))
        ;; Withdrawal must work even if the assignment stores go offline.
        (reset! members {:epoch 5 :nodes []})
        (gate/withdraw! dir "feed" p "review" strong)
        (assert (nil? (resolve)))))
    (finally
      (doseq [c (into voters [x y z out])] (d/close! c))
      (doseq [n (into names ["x" "y" "z" "out"]) suffix ["" ".blobs"]]
        (ec.io.files/rm-rf (str root n suffix))))))
