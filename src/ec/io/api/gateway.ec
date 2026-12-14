(ns ^:native ec.io.api.gateway
  "One reviewed disclosure stream on a trusted three-voter directory.
   This additional fence cannot grant provider access. Keep the stream
   dedicated to one principal, policy revision and set of covered tasks."
  (:require [datom.replica.attributes :as a] [datom.replica.ballot :as ballot]
            [datom.replica.repair :as repair]))

(defn- check-state [dir stream policy scope state]
  (let [{:keys [floor through epoch tenure revision]} state]
    (a/check (and (= (:ballot/group dir) (:group state))
                  (= stream (:stream state)) (= scope (:scope state)) (a/label? scope)
                  (= (:version policy) (:policy state)) (a/valid-plan? policy)
                  (int? (:revision state)) (pos? (:revision state))
                  (contains? state :owner)
                  (or (nil? (:owner state)) (a/label? (:owner state)))
                  (case (:kind state)
                    :gateway.v1
                    (and (vector? floor) (<= (count floor) 32)
                         (every? #(and (string? %) (re-matches #"[a-f0-9]{64}" %)) floor)
                         (= floor (vec (sort (distinct floor)))))
                    :gateway.v2
                    (and (int? epoch) (pos? epoch) (int? tenure) (<= 1 tenure revision)
                         (map? through) (int? (:high through)) (<= 0 (:high through) 100000000)
                         (string? (:prefix through)) (re-matches #"[a-f0-9]{64}" (:prefix through))
                         (or (pos? (:high through)) (= (:version policy) (:prefix through))))
                    false)) :wrong-gateway)
    state))

(defn current!
  "Recover the current assignment. Propagate quorum failure to the caller."
  [dir stream policy scope]
  (when-let [state (ballot/latest! dir stream nil)]
    (check-state dir stream policy scope state)))

(defn- commit! [dir stream policy scope prior owner evidence]
  (let [state (check-state dir stream policy scope
                (assoc evidence :group (:ballot/group dir) :stream stream
                       :policy (:version policy) :scope scope :owner owner
                       :revision (inc (get prior :revision 0))))]
    (ballot/decide! dir stream prior state)
    state))

(defn assign!
  "Trusted coordinator only. Check the target's durable source before
   changing owners. Carry every prior requirement across this bounded
   handoff chain. A withdrawn stream requires fresh provisioning."
  [dir stream policy scope prior owner target required]
  (a/check (and (a/label? owner) (vector? required) (<= (count required) 32)
                (every? string? required)) :invalid-assignment)
  (when prior
    (check-state dir stream policy scope prior)
    (a/check (:owner prior) :withdrawn)
    (a/check (= :gateway.v1 (:kind prior)) :cut-required))
  (let [floor (vec (sort (distinct (into required (:floor prior)))))]
    (a/check (<= (count floor) 32) :floor-limit)
    (a/snapshot! target policy floor)
    (commit! dir stream policy scope prior owner {:kind :gateway.v1 :floor floor})))

(defn assign-through!
  "Install a trusted repair source [owner epoch]. Check that its current
   durable head covers the former owner's protected history. A different
   order needs the former source's repair receipt. Changes since the last
   protected read require repair and protection before acknowledging them."
  [dir stream policy scope prior owner target epoch]
  (a/check (and (a/label? owner) (int? epoch) (pos? epoch)) :invalid-assignment)
  (when prior
    (check-state dir stream policy scope prior)
    (a/check (:owner prior) :withdrawn))
  (let [db (a/snapshot! target policy (get prior :floor []))
        through (a/head db policy)]
    (when (= :gateway.v2 (:kind prior))
      (repair/check-coverage! db policy (:through prior) through [(:owner prior) (:epoch prior)]))
    (commit! dir stream policy scope prior owner
             {:kind :gateway.v2 :epoch epoch :through through :tenure (inc (get prior :revision 0))})))

(defn- protect! [dir stream policy scope state source]
  ;; An observed advance and a competing transfer race for the same
  ;; majority slot. Losing the vote must prevent delivery.
  (let [db (a/snapshot! source policy)
        through (a/head db policy)]
    (a/check-cut! db policy (:through state) [])
    (when (not= through (:through state))
      (commit! dir stream policy scope state (:owner state) (assoc state :through through)))
    ;; Advancing the input never extends the lifetime of an old owner.
    (a/digest [:gateway.v2 (:group state) stream (:version policy) scope
               (:owner state) (:epoch state) (:tenure state)])))

(defn withdraw!
  "Close the shared disclosure gate. On a lost reply recover current!
   before acknowledging withdrawal. Retire the local grants separately."
  [dir stream policy scope prior]
  (check-state dir stream policy scope prior)
  (a/check (:owner prior) :withdrawn)
  (commit! dir stream policy scope prior nil prior))

(defn resolver
  "Pass this callback to disclosure on the trusted gateway. Pin the
   source used by the local sample and the host's principal/policy scope.
   A new owner tenure requires a fresh channel. In cut mode protect the
   local head by majority before returning. Read current! again before a
   handoff or withdrawal, as new inputs can advance the decision revision."
  [dir stream policy scope owner source]
  (a/check (a/label? owner) :invalid-assignment)
  (fn []
    (let [state (current! dir stream policy scope)]
      (when (= owner (:owner state))
        (if (= :gateway.v2 (:kind state))
          (protect! dir stream policy scope state source)
          (do
            (a/snapshot! source policy (:floor state))
            (a/digest [(:group state) stream (:version policy) scope owner (:revision state) (:floor state)])))))))
