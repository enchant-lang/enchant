(ns ^:native ec.io.api.gateway
  "One reviewed disclosure stream on a trusted three-voter directory.
   This additional fence cannot grant provider access. Keep the stream
   dedicated to one principal, policy revision and set of covered tasks."
  (:require [datom.replica.attributes :as a] [datom.replica.ballot :as ballot]))

(defn- check-state [dir stream policy scope state]
  (let [floor (:floor state)]
    (a/check (and (= :gateway.v1 (:kind state)) (= (:ballot/group dir) (:group state))
                  (= stream (:stream state)) (= scope (:scope state)) (a/label? scope)
                  (= (:version policy) (:policy state)) (a/valid-plan? policy)
                  (int? (:revision state)) (pos? (:revision state))
                  (contains? state :owner)
                  (or (nil? (:owner state)) (a/label? (:owner state)))
                  (vector? floor) (<= (count floor) 32)
                  (every? #(and (string? %) (re-matches #"[a-f0-9]{64}" %)) floor)
                  (= floor (vec (sort (distinct floor))))) :wrong-gateway)
    state))

(defn current!
  "Recover the current assignment. Propagate quorum failure to the caller."
  [dir stream policy scope]
  (when-let [state (ballot/latest! dir stream nil)]
    (check-state dir stream policy scope state)))

(defn- commit! [dir stream policy scope prior owner floor]
  (let [state (check-state dir stream policy scope
                {:kind :gateway.v1 :group (:ballot/group dir) :stream stream
                 :policy (:version policy) :scope scope :owner owner :floor floor
                 :revision (inc (get prior :revision 0))})]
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
    (a/check (:owner prior) :withdrawn))
  (let [floor (vec (sort (distinct (into required (:floor prior)))))]
    (a/check (<= (count floor) 32) :floor-limit)
    (a/snapshot! target policy floor)
    (commit! dir stream policy scope prior owner floor)))

(defn withdraw!
  "Close the shared disclosure gate. On a lost reply recover current!
   before acknowledging withdrawal. Retire the local grants separately."
  [dir stream policy scope prior]
  (check-state dir stream policy scope prior)
  (a/check (:owner prior) :withdrawn)
  (commit! dir stream policy scope prior nil (:floor prior)))

(defn resolver
  "Pass this callback to disclosure on the trusted gateway. Pin the
   source used by the local sample and the host's principal/policy scope.
   A changed decision requires opening a fresh authenticated channel."
  [dir stream policy scope owner source]
  (a/check (a/label? owner) :invalid-assignment)
  (fn []
    (let [state (current! dir stream policy scope)]
      (when (= owner (:owner state))
        (a/snapshot! source policy (:floor state))
        (a/digest [(:group state) stream (:version policy) scope owner (:revision state) (:floor state)])))))
